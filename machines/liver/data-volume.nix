{ config, pkgs, lib, ... }:

# Liver keeps its data on a Linode Block Storage volume, separate from the
# OS disk, so the OS disk can be rebuilt or resized without touching data and
# the data can grow (immich) without filling the OS disk.
#
# Each data directory is bind-mounted from the volume onto the path its
# service already uses, so no service configuration changes.
#
# Each top-level directory on the volume is a btrfs subvolume. btrbk keeps
# hourly/daily/weekly read-only snapshots of them in /srv/data/.snapshots/btrbk,
# and kago pulls those over WireGuard into its own data volume.
#
# Migrated here from the old Gentoo disk and the OS disk on 2026-12-21
# (mynix 2d02e38); the cutover baselines are in /srv/data/.snapshots/*.cutover.
let
  volume = "/dev/disk/by-id/scsi-0Linode_Volume_liver-data";
  data = "/srv/data";
  # Written once the volume held liver's data. Data units won't start
  # without it, so a blank volume (the wrong volume attached, autoformatted)
  # leaves them stopped instead of running on empty directories.
  marker = "${data}/.migrated";

  # bind target -> { src = path under ${data}; ro; }
  binds = {
    "/var/spool/mail/vhosts".src = "mail";
    "/var/lib/ghost".src = "ghost";
    "/var/www/6bit.com" = { src = "www/6bit.com"; ro = true; };
    "/var/lib/couchmail".src = "couchmail";
    "/var/lib/prosody".src = "prosody";
    "/var/lib/spamassassin".src = "spamassassin";
    "/var/lib/acme".src = "acme";
    "/var/lib/private/acme-dns".src = "acme-dns";
    "/var/lib/immich".src = "immich";
    # nodatacow (chattr +C on the subvolume): postgres rewrites pages in
    # place, which fragments badly under CoW. btrbk snapshots still work.
    "/var/lib/postgresql".src = "postgresql";
  };

  # Resilio's home (peer identity, license, share DBs, folders/).
  resilio = "${data}/resilio";

  # Subvolumes btrbk snapshots. archive holds parked
  # Gentoo-era data (dockstacks, gentoo-db).
  subvolumes = [
    "mail" "ghost" "www" "couchmail" "prosody" "spamassassin" "acme"
    "acme-dns" "resilio" "archive" "immich" "postgresql"
  ];

  # Units that read or write the volume.
  dataUnits = [
    "postfix" "dovecot" "couchmail" "prosody" "spamd" "sa-learn-mailboxes"
    "sa-update" "acme-dns" "acme-setup" "acme-6bit.com" "acme-curiouslynerdy.com"
    "acme-order-renew-6bit.com" "acme-order-renew-curiouslynerdy.com"
    "nginx" "docker-ghost" "docker-sync" "btrbk-data"
    "postgresql" "postgresql-setup" "immich-server" "immich-machine-learning"
  ];
in
{
  fileSystems = {
    ${data} = {
      device = volume;
      fsType = "btrfs";
      # A fresh Linode volume is blank; systemd-makefs formats it only when it
      # carries no filesystem.
      autoFormat = true;
      # Keep booting (and sshd up) if the volume fails to attach; dataUnits
      # won't start without it.
      options = [ "nofail" "noatime" "compress=zstd" ];
    };
    "/var/www/spub" = {
      device = "${resilio}/folders/public";
      depends = [ data ];
      fsType = "none";
      options = [ "bind" "nofail" "ro" ];
    };
  } // lib.mapAttrs (_: b: {
    device = "${data}/${b.src}";
    depends = [ data ];
    fsType = "none";
    options = [ "bind" "nofail" ] ++ lib.optional (b.ro or false) "ro";
  }) binds;

  systemd.services = lib.mkMerge [
    (lib.genAttrs dataUnits (_: {
      unitConfig = {
        # The binds, not just the volume: a failed bind would otherwise leave
        # the unit writing into the bare directory on the OS disk.
        RequiresMountsFor = [ data "/var/www/spub" ] ++ lib.attrNames binds;
        ConditionPathExists = marker;
      };
    }))
    {
      # Resilio against an empty folder would push the "deletions" to peers.
      docker-sync.unitConfig.ConditionPathIsDirectory = "${resilio}/config";
      # btrbk does not create its snapshot_dir; it runs as the btrbk user, so
      # make it as root ("+").
      btrbk-data.serviceConfig.ExecStartPre =
        "+${pkgs.coreutils}/bin/mkdir -p ${data}/.snapshots/btrbk";
    }
  ];

  virtualisation.oci-containers.containers.sync.volumes = [ "${resilio}:/mnt/sync" ];

  services.btrbk.instances.data = {
    onCalendar = "hourly";
    settings = {
      snapshot_preserve_min = "2h";
      snapshot_preserve = "48h 14d 8w";
      volume.${data} = {
        snapshot_dir = ".snapshots/btrbk";
        subvolume = lib.genAttrs subvolumes (_: { });
      };
    };
  };

  # kago pulls the snapshots over WireGuard (machines/kago/liver-backup.nix):
  # list and send only, it cannot create or delete anything here.
  services.btrbk.sshAccess = [{
    key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBCwZ4CZ50Rc4a4fGNXc/vY7bDFZ7MngaXxXpDexHWGf btrbk@kago";
    roles = [ "info" "send" ];
  }];
  # ...and only from kago's tunnel address.
  services.openssh.extraConfig = ''
    Match User btrbk Address *,!10.100.0.2
      PubkeyAuthentication no
  '';

  # TEMP: unrestricted root for ada while the data volume work is under way
  # (josh, 2026-12-21). Remove when it's done.
  security.sudo.extraRules = [{
    users = [ "ada" ];
    commands = [ { command = "ALL"; options = [ "NOPASSWD" ]; } ];
  }];
  warnings = [ "TEMP: ada has unrestricted NOPASSWD sudo on liver (data-volume.nix); remove after the data volume work" ];
}
