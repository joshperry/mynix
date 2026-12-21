{ config, pkgs, lib, ... }:

# Liver keeps its data on a Linode Block Storage volume, separate from the
# OS disk, so the OS disk can be rebuilt or resized without touching data and
# the data can grow (immich) without filling the OS disk.
#
# Each data directory is bind-mounted from the volume onto the path its
# service already uses, so no service configuration changes.
#
# Migration from the old Gentoo disk (/mnt/old) and the OS disk is a
# two-step deploy, gated by `migrated`:
#   1. migrated = false: the volume is mounted, nothing uses it yet. Run
#      `sudo liver-data-migrate sync` (online warm copy, repeatable), then
#      `sudo liver-data-migrate cutover` (stops services, final copy,
#      unmounts the old binds, writes the marker).
#   2. migrated = true: deploy; the binds now come from the volume. Then
#      `sudo liver-data-migrate start` if anything is still stopped.
let
  migrated = false;

  volume = "/dev/disk/by-id/scsi-0Linode_Volume_liver-data";
  data = "/srv/data";
  marker = "${data}/.migrated";

  # bind target -> { src = path under ${data}; old = migration source; ro; }
  binds = {
    "/var/spool/mail/vhosts" = { src = "mail"; old = "/mnt/old/var/spool/mail/vhosts"; };
    "/var/lib/ghost" = { src = "ghost"; old = "/mnt/old/home/josh/dockstacks/curiouslynerdy/ghost/content"; };
    "/var/www/6bit.com" = { src = "www/6bit.com"; old = "/mnt/old/var/www/6bit.com"; ro = true; };
    "/var/lib/couchmail" = { src = "couchmail"; old = "/var/lib/couchmail"; };
    "/var/lib/prosody" = { src = "prosody"; old = "/var/lib/prosody"; };
    "/var/lib/spamassassin" = { src = "spamassassin"; old = "/var/lib/spamassassin"; };
    "/var/lib/acme" = { src = "acme"; old = "/var/lib/acme"; };
    "/var/lib/private/acme-dns" = { src = "acme-dns"; old = "/var/lib/private/acme-dns"; };
  };

  # Resilio's home (peer identity, license, share DBs, folders/). The live
  # docker named volume `sync_storage` is a fresh install that came back when
  # autoUpgrade reverted the unmerged ada/liver-resilio fix (91cd9b2); the
  # real home is the Gentoo-era volume.
  resilioOld = "/mnt/old/var/lib/docker/volumes/sync_sync_storage/_data";
  resilio = "${data}/resilio";

  # Parked, not served: old docker-compose stacks (minecraft, zomboid, q3, ...)
  archive = [
    { from = "/mnt/old/home/josh/dockstacks"; to = "archive/dockstacks"; }
  ];

  # Units that read or write the volume. They refuse to start unless the
  # volume is mounted and migrated, so a missing or wrong (blank,
  # autoformatted) volume stops them instead of letting them write to empty
  # directories on the OS disk (resilio would propagate the "deletions").
  dataUnits = [
    "postfix" "dovecot" "couchmail" "prosody" "spamd" "sa-learn-mailboxes"
    "sa-update" "acme-dns" "acme-setup" "acme-6bit.com" "acme-curiouslynerdy.com"
    "acme-order-renew-6bit.com" "acme-order-renew-curiouslynerdy.com"
    "nginx" "docker-ghost" "docker-sync"
  ];

  rsync = "${pkgs.rsync}/bin/rsync -aHAX --numeric-ids --info=stats1";

  migrate = pkgs.writeShellApplication {
    name = "liver-data-migrate";
    runtimeInputs = with pkgs; [ coreutils util-linux systemd docker btrfs-progs gawk ];
    text = ''
      mountpoint -q ${data} || { echo "${data} is not mounted" >&2; exit 1; }
      if [ -e ${marker} ] && [ "''${1:-}" != start ]; then
        echo "already migrated (${marker} exists)" >&2; exit 1
      fi

      copy() { # src dst (under ${data}; its top-level dir is a subvolume)
        local rel=''${2#${data}/}
        local top=${data}/''${rel%%/*}
        [ -e "$top" ] || btrfs subvolume create "$top"
        mkdir -p "$2"
        echo ">> $1 -> $2"
        ${rsync} --delete "$1/" "$2/"
      }

      copy_all() {
        ${lib.concatStrings (lib.mapAttrsToList (_: b: ''
          copy ${b.old} ${data}/${b.src}
        '') binds)}
        copy ${resilioOld} ${resilio}
      }

      units=(${lib.concatMapStringsSep " " (u: "${u}.service") dataUnits})

      case "''${1:-}" in
        sync)
          copy_all
          ${lib.concatMapStrings (a: ''
            copy ${a.from} ${data}/${a.to}
          '') archive}
          ;;
        cutover)
          systemctl stop "''${units[@]}" ${lib.concatStringsSep " " [
            "acme-renew-6bit.com.timer" "acme-renew-curiouslynerdy.com.timer"
            "sa-learn-mailboxes.timer" "sa-update.timer"
          ]}
          copy_all
          for m in ${lib.concatStringsSep " " (lib.attrNames binds)} /var/www/spub /var/lib/couchdb; do
            if mountpoint -q "$m"; then umount "$m"; fi
          done
          touch ${marker}
          # Read-only baseline of every subvolume as of the cutover.
          mkdir -p ${data}/.snapshots
          for sv in $(btrfs subvolume list -o ${data} | awk '{print $NF}'); do
            case "$sv" in .snapshots/*) continue ;; esac
            btrfs subvolume snapshot -r "${data}/$sv" "${data}/.snapshots/$sv.cutover"
          done
          echo "cutover done; deploy with migrated = true, then: liver-data-migrate start"
          ;;
        start)
          [ -e ${marker} ] || { echo "not migrated yet" >&2; exit 1; }
          systemctl start local-fs.target
          systemctl start "''${units[@]}" timers.target
          docker volume rm sync_storage 2>/dev/null || true
          ;;
        *)
          echo "usage: liver-data-migrate sync|cutover|start" >&2; exit 2 ;;
      esac
    '';
  };
in
{
  fileSystems = lib.mkMerge [
    {
      ${data} = {
        device = volume;
        # btrfs for snapshots (and send/receive backups to kago, also btrfs).
        # Each top-level data dir is its own subvolume so it can be
        # snapshotted on its own.
        fsType = "btrfs";
        # A fresh Linode volume is blank; systemd-makefs formats it only when
        # it carries no filesystem.
        autoFormat = true;
        # Keep booting (and sshd up) if the volume fails to attach; dataUnits
        # won't start without it.
        options = [ "nofail" "noatime" "compress=zstd" ];
      };
    }

    (lib.mkIf migrated (
      lib.mapAttrs (_: b: {
        device = "${data}/${b.src}";
        depends = [ data ];
        fsType = "none";
        options = [ "bind" "nofail" ] ++ lib.optional (b.ro or false) "ro";
      }) binds // {
        "/var/www/spub" = {
          device = "${resilio}/folders/public";
          depends = [ data ];
          fsType = "none";
          options = [ "bind" "nofail" "ro" ];
        };
      }))

    # Pre-migration: the Gentoo-era binds from the old disk.
    (lib.mkIf (!migrated) (lib.mapAttrs (_: v: {
      device = "/mnt/old/${v.src}";
      depends = [ "/mnt/old" ];
      fsType = "none";
      options = [ "bind" ] ++ lib.optional (v.ro or false) "ro";
    }) {
      "/var/spool/mail/vhosts".src = "var/spool/mail/vhosts";
      "/var/lib/couchdb".src = "var/lib/couchdb";
      "/var/lib/ghost".src = "home/josh/dockstacks/curiouslynerdy/ghost/content";
      "/var/www/6bit.com" = { src = "var/www/6bit.com"; ro = true; };
      "/var/www/spub" = { src = "var/lib/docker/volumes/sync_sync_storage/_data/folders/public"; ro = true; };
    }))
  ];

  systemd.services = lib.mkIf migrated (lib.mkMerge [
    (lib.genAttrs dataUnits (_: {
      unitConfig = {
        # The binds, not just the volume: a failed bind would otherwise leave
        # the unit writing into the bare directory on the OS disk.
        RequiresMountsFor = [ data "/var/www/spub" ] ++ lib.attrNames binds;
        ConditionPathExists = marker;
      };
    }))
    { docker-sync.unitConfig.ConditionPathIsDirectory = "${resilio}/config"; }
  ]);

  virtualisation.oci-containers.containers.sync.volumes =
    lib.mkIf migrated (lib.mkForce [ "${resilio}:/mnt/sync" ]);

  environment.systemPackages = [ migrate ];

  # TEMP: unrestricted root for ada while the data volume work is under way
  # (josh, 2026-12-21). Remove when it's done.
  security.sudo.extraRules = [{
    users = [ "ada" ];
    commands = [ { command = "ALL"; options = [ "NOPASSWD" ]; } ];
  }];
  warnings = [ "TEMP: ada has unrestricted NOPASSWD sudo on liver (data-volume.nix); remove after the data volume migration" ];
}
