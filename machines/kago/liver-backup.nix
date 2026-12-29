{ pkgs, ... }:
# Pull backups of liver's data volume over the WireGuard mesh
# (modules/networking/wg-mesh.nix).
# liver snapshots its /srv/data subvolumes hourly with btrbk
# (machines/liver/data-volume.nix); kago pulls them as incremental btrfs
# sends into /mnt/md0/@backup/liver, logging in as liver's `btrbk` user,
# which may only list and send.
let
  key = "/var/lib/btrbk/liver_ed25519";
in
{
  # The ssh key for liver, generated here on first boot; it never leaves kago.
  # Its public half is in liver's services.btrbk.sshAccess.
  systemd.services.btrbk-liver-key = {
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = "btrbk";
      Group = "btrbk";
    };
    # Logs the public key (journalctl -u btrbk-liver-key), since btrbk's home
    # is private.
    script = ''
      [ -e ${key} ] || ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -C btrbk@kago -f ${key}
      cat ${key}.pub
    '';
  };

  # liver's host key at its mesh name (also nix-pinned on signi).
  programs.ssh.knownHosts.liver-mesh = {
    hostNames = [ "liver.mesh.internal" "10.101.0.1" ];
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOyRuKkv7YgbRHUs9X5OFYxIbxklXYuOqUT4/bBP0Wm4";
  };

  # btrbk does not create its target.
  systemd.tmpfiles.rules = [ "d /mnt/md0/@backup/liver 0755 root root -" ];

  services.btrbk.instances.liver = {
    # liver snapshots on the hour.
    onCalendar = "*:15";
    settings = {
      ssh_identity = key;
      ssh_user = "btrbk";
      # liver makes and expires its own snapshots; kago only copies them.
      snapshot_create = "no";
      snapshot_preserve_min = "all";
      target_preserve_min = "no";
      # btrbk only transfers snapshots the target policy keeps, so the hourly
      # level is what keeps kago within an hour of liver.
      target_preserve = "24h 14d 8w 12m";
      volume."ssh://liver.mesh.internal/srv/data" = {
        snapshot_dir = ".snapshots/btrbk";
        target = "/mnt/md0/@backup/liver";
        subvolume = {
          mail = { }; ghost = { }; www = { }; couchmail = { }; prosody = { };
          immich = { }; postgresql = { };
          spamassassin = { }; acme = { }; acme-dns = { }; resilio = { };
          archive = { };
        };
      };
    };
  };
}
