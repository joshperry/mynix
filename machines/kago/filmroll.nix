{ pkgs, kago-notify, ... }:
# Batch camera uploads (vsftpd, janus -> camftp/batch) are sorted into
# darktable film rolls once camftp/batch has been quiet for a while:
#
#   camftp/batch/DSC01234.ARW  ->  filmrolls/2026/05-06/20260506_0042.ARW
#
# then josh imports filmrolls (recursive, new files only) in darktable. The
# same tool sorted the old flat dump (filmroll) on 2026-12-18; see
# sort-filmroll.py for naming, sidecars and --undo.
#
# Only while camftp/batch/run exists: delete it to pause sorting (e.g. to
# work on uploaded files); a run in progress stops before moving anything.
# Live (shoot-and-upload) transfers are meant for a different tool: a shot
# trickling in over more than quietMinutes would be split across runs.
let
  pic = "/mnt/md0/media/pic";
  src = "${pic}/camftp/batch";
  flag = "${src}/run";
  dest = "${pic}/filmrolls";
  quietMinutes = 3;

  sort-filmroll = pkgs.runCommand "sort-filmroll" {
    nativeBuildInputs = [ pkgs.makeWrapper ];
  } ''
    install -Dm755 ${./sort-filmroll.py} $out/libexec/sort-filmroll.py
    makeWrapper ${pkgs.python3}/bin/python3 $out/bin/sort-filmroll \
      --add-flags $out/libexec/sort-filmroll.py \
      --prefix PATH : ${pkgs.exiftool}/bin
  '';

  # Run only when the flag exists, src holds a non-empty file and nothing in
  # it (files or the directory itself) changed in the last quietMinutes.
  # vsftpd deletes failed uploads (delete_failed_uploads), so a quiet dir has
  # whole files.
  quiet = pkgs.writeShellScript "camftp-quiet" ''
    export PATH=${pkgs.findutils}/bin
    [ -e ${flag} ] || exit 1
    [ -n "$(find ${src} -maxdepth 1 -type f ! -name run -size +0 -print -quit)" ] || exit 1
    [ -z "$(find ${src} -maxdepth 1 ! -name run -mmin -${toString quietMinutes} -print -quit)" ]
  '';

  # Runs as janus; leaves a summary for notify (root: the XMPP secret is
  # root-only) when anything moved.
  run = pkgs.writeShellScript "camftp-sort" ''
    out=$(${sort-filmroll}/bin/sort-filmroll --apply --flag ${flag} ${src} ${dest} 2>&1)
    status=$?
    printf '%s\n' "$out"
    [ $status -eq 0 ] || exit $status
    if printf '%s\n' "$out" | grep -q '^moved '; then
      printf '%s\n' "$out" | grep -E '^[0-9]{4}-|shots,' > "$RUNTIME_DIRECTORY/summary"
    fi
  '';

  notify = pkgs.writeShellScript "camftp-sort-notify" ''
    f=/run/camftp-sort/summary
    [ -s "$f" ] || exit 0
    ${kago-notify}/bin/kago-notify -p low "camera photos sorted" - < "$f" || true
    rm -f "$f"
  '';
in
{
  environment.systemPackages = [ sort-filmroll ];

  systemd.services.camftp-sort = {
    description = "Sort camera uploads into darktable film rolls";
    path = [ pkgs.gnugrep ];
    onFailure = [ "kago-notify-failure@%n.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecCondition = quiet;
      ExecStart = run;
      ExecStartPost = "+${notify}";
      RuntimeDirectory = "camftp-sort";
      # The upload user; camftp and filmrolls are nas rwx (default ACLs too).
      User = "janus";
      SupplementaryGroups = [ "nas" ];
      ProtectSystem = "strict";
      # One path covering both: separate ReadWritePaths are separate bind
      # mounts in the unit's namespace, and rename() across them is EXDEV.
      ReadWritePaths = [ pic ];
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };

  systemd.timers.camftp-sort = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "minutely";
    };
  };
}
