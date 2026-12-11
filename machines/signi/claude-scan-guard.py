# Claude Code PreToolUse hook: refuse recursive filesystem scans that would
# walk into the kago NAS automounts (/mnt/kago, /mnt/kagobu: ~24TB of
# CIFS over the LAN). A scan rooted at / once read 53GB off the NAS and kept
# its RAID5 disks seeking for hours (2026-12-09).
#
# Covers the Grep and Glob tools (their search root), and Bash commands that
# run find/grep -r/rg/ugrep/fd/du/tree/ls -R. Bash is parsed heuristically:
# it catches the plain cases, not every way of writing a shell command.
#
# A blocked call exits 2; Claude Code shows stderr to the model.

import json
import os
import re
import shlex
import sys

MOUNTS = ("/mnt/kago", "/mnt/kagobu")

# Commands that only wrap another command: look past them for the tool.
WRAPPERS = {"sudo", "sudoex", "doas", "nice", "ionice", "env", "command",
            "time", "timeout", "nohup", "stdbuf", "xargs", "exec", "chrt",
            "systemd-run", "nix-shell", "unbuffer"}

# Always recursive.
RECURSIVE = {"find", "rg", "ugrep", "ug", "fd", "fdfind", "du", "tree",
             "bfs", "ncdu", "updatedb"}
# Recursive only with a flag.
GREPS = {"grep", "egrep", "fgrep", "zgrep"}

GLOB_CHARS = re.compile(r"[*?\[{]")


def dangerous(path):
    """True if scanning from path would descend into a NAS mount."""
    p = os.path.normpath(path)
    for m in MOUNTS:
        # / and /mnt contain the mounts; the mount roots are the whole share.
        if p == m or m.startswith(p.rstrip("/") + "/"):
            return True
    return False


def literal_root(token, cwd):
    """The directory a path-or-glob argument starts from."""
    token = os.path.expanduser(token)
    m = GLOB_CHARS.search(token)
    if m:
        token = os.path.dirname(token[:m.start()]) or "."
    return os.path.join(cwd, token)


def block(what, root):
    print(
        f"Blocked: {what} would scan {root}, which reaches the kago NAS "
        f"automounts ({', '.join(MOUNTS)}, ~24TB over the network). "
        "Search a specific directory instead (e.g. the project, /nix/store/<path>, "
        "/home/josh/dev). For find/du/rg/fd/tree, -xdev / -x / --one-file-system "
        "keeps the scan off other filesystems. A subdirectory of a NAS mount is "
        "fine if you really mean to search the NAS.",
        file=sys.stderr)
    sys.exit(2)


def stays_on_fs(tool, args):
    for a in args:
        if a in ("--one-file-system",):
            return True
        if tool in ("find", "bfs") and a in ("-xdev", "-mount"):
            return True
        if tool == "fd" or tool == "fdfind":
            if a == "--mount":
                return True
        if tool in ("du", "tree") and re.fullmatch(r"-[A-Za-z]*x[A-Za-z]*", a):
            return True
    return False


def is_recursive(tool, args):
    if tool in RECURSIVE:
        return True
    if tool in GREPS:
        return any(a in ("--recursive", "--dereference-recursive",
                         "--directories=recurse")
                   or re.fullmatch(r"-[A-Za-z]*[rR][A-Za-z]*", a)
                   for a in args)
    if tool == "ls":
        return any(a == "--recursive" or re.fullmatch(r"-[A-Za-z]*R[A-Za-z]*", a)
                   for a in args)
    return False


def split_commands(command):
    """Split a shell command line into simple commands (lists of words)."""
    try:
        lex = shlex.shlex(command, posix=True, punctuation_chars=";&|()<>")
        lex.whitespace_split = True
        lex.commenters = ""
        words = list(lex)
    except ValueError:
        words = command.split()
    cmds, cur = [], []
    for w in words:
        if w and all(c in ";&|()<>" for c in w):
            if cur:
                cmds.append(cur)
            cur = []
        else:
            cur.append(w)
    if cur:
        cmds.append(cur)
    return cmds


def check_bash(command, cwd, depth=0):
    for words in split_commands(command):
        # Leading VAR=value assignments.
        while words and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
            words = words[1:]
        if not words:
            continue
        name = os.path.basename(words[0])
        if name == "cd" and len(words) > 1:
            cwd = os.path.join(cwd, os.path.expanduser(words[1]))
            continue
        if name in ("bash", "sh", "zsh") and "-c" in words and depth < 3:
            i = words.index("-c")
            if i + 1 < len(words):
                check_bash(words[i + 1], cwd, depth + 1)
            continue
        idx = None
        if name in RECURSIVE | GREPS | {"ls"}:
            idx = 0
        elif name in WRAPPERS:
            for i, w in enumerate(words[1:], 1):
                if os.path.basename(w) in RECURSIVE | GREPS | {"ls"}:
                    idx = i
                    break
        if idx is None:
            continue
        tool = os.path.basename(words[idx])
        args = words[idx + 1:]
        if not is_recursive(tool, args) or stays_on_fs(tool, args):
            continue
        # grep-likes take the pattern as the first operand unless -e/-f give it.
        if tool in GREPS | {"rg", "ugrep", "ug", "fd", "fdfind"} and not any(
                a in ("-e", "-f", "--regexp", "--file")
                or a.startswith(("--regexp=", "--file="))
                or re.fullmatch(r"-[A-Za-z]*[ef].*", a)
                for a in args):
            for i, a in enumerate(args):
                if not a.startswith("-"):
                    args = args[:i] + args[i + 1:]
                    break
        # Any argument naming a dangerous root blocks; options and patterns
        # almost never normalise to /, /mnt or a mount root.
        for a in args:
            if a.startswith("-") and not a.startswith("/"):
                continue
            root = literal_root(a, cwd)
            if dangerous(root):
                block(f"`{tool}`", os.path.normpath(root))
        # No explicit path: these tools scan the working directory.
        if dangerous(cwd):
            if not any(a.startswith("/") and not dangerous(literal_root(a, cwd))
                       for a in args):
                block(f"`{tool}` in working directory", os.path.normpath(cwd))


def main():
    try:
        data = json.load(sys.stdin)
    except ValueError:
        return
    tool = data.get("tool_name", "")
    inp = data.get("tool_input") or {}
    cwd = data.get("cwd") or os.getcwd()

    if tool == "Grep":
        root = os.path.join(cwd, os.path.expanduser(inp.get("path") or "."))
        if dangerous(root):
            block("the Grep tool", os.path.normpath(root))
    elif tool == "Glob":
        base = os.path.join(cwd, os.path.expanduser(inp.get("path") or "."))
        pattern = inp.get("pattern") or ""
        root = literal_root(pattern, base) if pattern.startswith(("/", "~")) else base
        if dangerous(root):
            block("the Glob tool", os.path.normpath(root))
    elif tool == "Bash":
        check_bash(inp.get("command") or "", cwd)


if __name__ == "__main__":
    main()
