#!/usr/bin/env python3
"""Sort a flat camera dump into darktable-style film rolls.

    SRC/DSC01234.ARW (+ .xmp)  ->  DEST/2024/05-03/20240503_0042.ARW (+ .xmp)

(darktable copy & import pattern for the same layout: $(YEAR)/$(MONTH)-$(DAY))

- Date comes from EXIF DateTimeOriginal (fallbacks: CreateDate, file mtime).
- Sequence is per day, ordered by capture time; files sharing a stem
  (DSC01234.ARW + DSC01234.JPG) are one shot and get the same number.
- Numbering continues after the highest number already in a day directory,
  so later dumps can be sorted into the same tree.
- Sidecars (name.ext.xmp, and darktable duplicates name_NN.ext.xmp) move
  with their image; xmpMM:DerivedFrom is rewritten to the new name.
- Files are renamed (same filesystem only), never copied or overwritten.
- --cache FILE keeps the EXIF dates read (keyed by path, size, mtime), so a
  dry run can feed --apply without exiftool going through everything again.
- --flag FILE: only move while FILE exists (checked again after reading EXIF,
  right before moving), so deleting it stops a run.
- Dry run unless --apply. Every move is appended to an undo log in DEST;
  `--undo LOG` reverses it.

Co-authored by Ada and Joshua Perry.
"""
import argparse, collections, datetime, json, os, re, subprocess, sys

IMAGE_EXTS = {"arw", "jpg", "jpeg", "hif", "heif", "heic", "dng", "tif", "tiff"}
SEQ_RE = re.compile(r"^(\d{8})_(\d+)(?:_\d+)?\.")


def die(msg):
    sys.exit(f"error: {msg}")


def exif_dates(paths):
    """Return {path: datetime or None} via one exiftool run."""
    out = {}
    if not paths:
        return out
    args = ["exiftool", "-json", "-fast2", "-q", "-q",
            "-DateTimeOriginal", "-SubSecTimeOriginal", "-CreateDate",
            "-d", "%Y-%m-%dT%H:%M:%S", "-@", "-"]
    p = subprocess.run(args, input="\n".join(paths), capture_output=True,
                       text=True)
    for rec in json.loads(p.stdout or "[]"):
        dt = None
        for key in ("DateTimeOriginal", "CreateDate"):
            v = rec.get(key)
            if isinstance(v, str) and not v.startswith("0000"):
                try:
                    dt = datetime.datetime.fromisoformat(v)
                    break
                except ValueError:
                    pass
        if dt is not None:
            sub = str(rec.get("SubSecTimeOriginal", "") or "")
            if sub.isdigit():
                dt = dt.replace(microsecond=int(sub[:6].ljust(6, "0")))
        out[rec["SourceFile"]] = dt
    return out


def sidecars(src_dir, name, names):
    """Sidecars belonging to image `name`: (sidecar, version suffix)."""
    found = []
    if name + ".xmp" in names:
        found.append((name + ".xmp", ""))
    stem, ext = name.rsplit(".", 1)
    dup = re.compile(re.escape(stem) + r"_(\d{2,})\." + re.escape(ext) + r"\.xmp$")
    for n in names:
        m = dup.match(n)
        if m:
            found.append((n, "_" + m.group(1)))
    return found


def next_seq(day_dir):
    hi = 0
    if os.path.isdir(day_dir):
        for n in os.listdir(day_dir):
            m = SEQ_RE.match(n)
            if m:
                hi = max(hi, int(m.group(2)))
    return hi + 1


def cached_dates(paths, cache_file):
    """exif_dates() with a JSON cache; only unknown/changed files hit exiftool."""
    cache = {}
    if cache_file and os.path.exists(cache_file):
        with open(cache_file) as f:
            cache = json.load(f)
    out, todo = {}, []
    for p in paths:
        st = os.stat(p)
        key = [st.st_size, st.st_mtime_ns]
        c = cache.get(p)
        if c and c["key"] == key:
            out[p] = c["dt"] and datetime.datetime.fromisoformat(c["dt"])
        else:
            todo.append(p)
    print(f"reading EXIF from {len(todo)} images "
          f"({len(paths) - len(todo)} cached)...", file=sys.stderr)
    for p, dt in exif_dates(todo).items():
        out[p] = dt
    for p in todo:
        st = os.stat(p)
        dt = out.get(p)
        cache[p] = {"key": [st.st_size, st.st_mtime_ns],
                    "dt": dt.isoformat() if dt else None}
    if cache_file and todo:
        tmp = cache_file + ".tmp"
        with open(tmp, "w") as f:
            json.dump(cache, f)
        os.replace(tmp, cache_file)
    return out


def plan(src, dest, cache_file):
    names = set(os.listdir(src))
    images, warnings = [], []
    for n in sorted(names):
        p = os.path.join(src, n)
        if not (os.path.isfile(p) and not os.path.islink(p) and "." in n
                and n.rsplit(".", 1)[1].lower() in IMAGE_EXTS):
            continue                               # subdirs, sidecars, other
        if os.path.getsize(p) == 0:
            warnings.append(f"empty file, leaving it: {n}")
            continue
        images.append(n)
    dates = cached_dates([os.path.join(src, n) for n in images], cache_file)

    shots = collections.defaultdict(list)          # stem -> [(name, dt)]
    for n in images:
        p = os.path.join(src, n)
        dt = dates.get(p)
        if dt is None:
            dt = datetime.datetime.fromtimestamp(os.stat(p).st_mtime)
            warnings.append(f"no EXIF date, using mtime {dt:%F %T}: {n}")
        shots[n.split(".", 1)[0]].append((n, dt))

    days = collections.defaultdict(list)           # date -> [(dt, stem)]
    for stem, members in shots.items():
        dts = [dt for _, dt in members]
        if max(dts) - min(dts) > datetime.timedelta(seconds=2):
            warnings.append(f"members of {stem} differ in time "
                            f"({min(dts)} .. {max(dts)}); using earliest")
        days[min(dts).date()].append((min(dts), stem))

    moves = []                                     # (src, dst, kind)
    for day in sorted(days):
        day_dir = os.path.join(dest, f"{day:%Y}", f"{day:%m-%d}")
        seq = next_seq(day_dir)
        for _, stem in sorted(days[day]):
            base = f"{day:%Y%m%d}_{seq:04d}"
            for n, _ in sorted(shots[stem]):
                ext = n.rsplit(".", 1)[1]
                new = f"{base}.{ext}"
                moves.append((os.path.join(src, n),
                              os.path.join(day_dir, new), "image", n, new))
                for sc, ver in sidecars(src, n, names):
                    moves.append((os.path.join(src, sc),
                                  os.path.join(day_dir, f"{base}{ver}.{ext}.xmp"),
                                  "xmp", n, new))
            seq += 1
    return moves, days, warnings


def rewrite_xmp(src, dst, image):
    """Write src sidecar to dst with DerivedFrom pointing at `image`."""
    with open(src, encoding="utf-8") as f:
        text = f.read()
    text, n = re.subn(r'xmpMM:DerivedFrom="[^"]*"',
                      f'xmpMM:DerivedFrom="{image}"', text, count=1)
    fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o666)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    st = os.stat(src)
    os.utime(dst, ns=(st.st_atime_ns, st.st_mtime_ns))
    os.unlink(src)


def move(src, dst, kind, image):
    if os.path.lexists(dst):
        die(f"refusing to overwrite {dst}")
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if kind == "xmp":
        rewrite_xmp(src, dst, image)
    else:
        os.rename(src, dst)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("src", nargs="?", help="flat directory of camera files")
    ap.add_argument("dest", nargs="?", help="root of the film roll tree")
    ap.add_argument("--apply", action="store_true", help="actually move files")
    ap.add_argument("--cache", metavar="FILE",
                    help="EXIF date cache to read and update (JSON)")
    ap.add_argument("--flag", metavar="FILE",
                    help="exit without moving anything unless FILE exists")
    ap.add_argument("--undo", metavar="LOG", help="reverse a previous --apply")
    a = ap.parse_args()

    if a.undo:
        with open(a.undo) as f:
            entries = [l.rstrip("\n").split("\t") for l in f if l.strip()]
        for src, dst, kind, old, new in reversed(entries):
            move(dst, src, kind, old)
            print(f"{dst} -> {src}")
        print(f"undid {len(entries)} moves", file=sys.stderr)
        return

    if not (a.src and a.dest):
        ap.error("src and dest are required")
    if a.flag and not os.path.exists(a.flag):
        print(f"{a.flag} missing, not running", file=sys.stderr)
        return
    src, dest = os.path.abspath(a.src), os.path.abspath(a.dest)
    os.makedirs(dest, exist_ok=True) if a.apply else None
    if a.apply and os.stat(src).st_dev != os.stat(dest).st_dev:
        die("src and dest are on different filesystems; this script only renames")

    moves, days, warnings = plan(src, dest,
                                 a.cache and os.path.abspath(a.cache))
    for w in warnings:
        print("warning:", w, file=sys.stderr)
    for day in sorted(days):
        print(f"{day}  {len(days[day]):5d} shots", file=sys.stderr)
    n_img = sum(1 for m in moves if m[2] == "image")
    print(f"{len(days)} days, {sum(map(len, days.values()))} shots, "
          f"{n_img} images, {len(moves) - n_img} sidecars", file=sys.stderr)

    if not a.apply:
        for s, d, *_ in moves:
            print(f"{os.path.relpath(s, src)}\t{os.path.relpath(d, dest)}")
        print("dry run; pass --apply to move", file=sys.stderr)
        return

    if not moves:
        return
    if a.flag and not os.path.exists(a.flag):
        print(f"{a.flag} removed, stopping before moving anything",
              file=sys.stderr)
        return
    log = os.path.join(dest, f".sort-filmroll-{datetime.datetime.now():%Y%m%dT%H%M%S}.tsv")
    with open(log, "w") as lf:
        for s, d, kind, old, new in moves:
            move(s, d, kind, new)
            lf.write(f"{s}\t{d}\t{kind}\t{old}\t{new}\n")
            lf.flush()
    print(f"moved {len(moves)} files; undo with: --undo {log}", file=sys.stderr)
    left = sorted(set(os.listdir(src)))
    if left:
        print(f"left in {src}: {', '.join(left)}", file=sys.stderr)


if __name__ == "__main__":
    main()
