{ config, pkgs, lib, utils, ... }:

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

  # Second volume (160G, added 2026-12-26), LUKS with a sops-held key
  # (secrets/liver-luks.yaml), joined to the same btrfs filesystem. It gives
  # room for a full immich upload and prune. The plan is to `btrfs device
  # remove` the unencrypted original afterwards, leaving the data on LUKS.
  # Linode-side encryption is off for it; this is the encryption.
  volume2 = "/dev/disk/by-id/scsi-0Linode_Volume_liver-data-2";
  crypt2 = "data2";
  crypt2Dev = "/dev/mapper/${crypt2}";
  crypt2Key = config.sops.secrets."luks/data2".path;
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

  sops.secrets."luks/data2".sopsFile = ../../secrets/liver-luks.yaml;

  systemd.services = lib.mkMerge [
    {
      # Opens the second volume before /srv/data mounts, LUKS-formatting it
      # first only if it carries no signature at all (a fresh Linode volume).
      # sops decrypts the key in activation, before any unit starts.
      liver-data2-unlock = {
        description = "Unlock the LUKS data volume ${volume2}";
        wantedBy = [ "multi-user.target" "srv-data.mount" ];
        before = [ "srv-data.mount" "shutdown.target" ];
        conflicts = [ "shutdown.target" ];
        requires = [ "${utils.escapeSystemdPath volume2}.device" ];
        after = [ "${utils.escapeSystemdPath volume2}.device" ];
        unitConfig.DefaultDependencies = false;
        # srv-data.mount sits on top: never close the device on a switch.
        restartIfChanged = false;
        path = [ pkgs.cryptsetup pkgs.util-linux pkgs.systemd ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStop = "-${pkgs.cryptsetup}/bin/cryptsetup close ${crypt2}";
        };
        script = ''
          if ! cryptsetup isLuks ${volume2}; then
            if blkid -p ${volume2} >/dev/null; then
              echo "${volume2} is not LUKS but has a signature; refusing to format" >&2
              blkid -p ${volume2} >&2
              exit 1
            fi
            # The key is 64 random bytes, so a slow KDF adds nothing; a
            # passphrase recovery slot should keep the argon2id default.
            cryptsetup luksFormat --batch-mode --type luks2 --label liver-data-2 \
              --pbkdf pbkdf2 --iter-time 200 --key-file ${crypt2Key} ${volume2}
          fi
          # --allow-discards: btrfs discard=async and fstrim reach the volume, so
          # Linode can reclaim freed space. It shows which blocks are free, not
          # contents. A switch does not reopen; it applies on the next boot.
          [ -e ${crypt2Dev} ] || cryptsetup open --allow-discards --key-file ${crypt2Key} ${volume2} ${crypt2}
          # The btrfs udev rule holds the original volume's device unit (which
          # srv-data.mount waits on) not-ready until every member is present,
          # and it only re-checks on that device's own events.
          udevadm settle
          udevadm trigger --action=change --settle ${volume}
        '';
      };

      # Adds the unlocked volume to the /srv/data filesystem once. It refuses
      # anything but a blank device or one already in this filesystem.
      # Remove this (and the unlock unit) BEFORE `btrfs device remove`-ing
      # data2: removal wipes its superblock, and this would add it back.
      liver-data2-join = {
        description = "Add ${crypt2Dev} to the ${data} btrfs filesystem";
        wantedBy = [ "multi-user.target" ];
        requires = [ "liver-data2-unlock.service" ];
        after = [ "liver-data2-unlock.service" ];
        unitConfig = {
          RequiresMountsFor = [ data ];
          ConditionPathExists = marker;
        };
        path = [ pkgs.btrfs-progs pkgs.util-linux ];
        serviceConfig.Type = "oneshot";
        script = ''
          fs=$(findmnt -no UUID ${data})
          type=$(blkid -p -o value -s TYPE ${crypt2Dev} || true)
          uuid=$(blkid -p -o value -s UUID ${crypt2Dev} || true)
          if [ "$type" = btrfs ] && [ "$uuid" = "$fs" ]; then
            echo "${crypt2Dev} is already in ${data} ($fs)"
            exit 0
          fi
          if [ -n "$type" ]; then
            echo "${crypt2Dev} holds $type $uuid, not ${data} ($fs); refusing" >&2
            exit 1
          fi
          btrfs device add ${crypt2Dev} ${data}
          btrfs filesystem show ${data}
        '';
      };
    }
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

  # kago pulls the snapshots over the mesh (machines/kago/liver-backup.nix):
  # list and send only, it cannot create or delete anything here.
  services.btrbk.sshAccess = [{
    key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBCwZ4CZ50Rc4a4fGNXc/vY7bDFZ7MngaXxXpDexHWGf btrbk@kago";
    roles = [ "info" "send" ];
  }];
  # ...and only from kago's mesh address (kago.mesh.internal).
  services.openssh.extraConfig = ''
    Match User btrbk Address *,!10.101.0.2
      PubkeyAuthentication no
  '';
}
