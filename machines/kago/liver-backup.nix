{ pkgs, ... }:
# Pull backups of liver's data volume over WireGuard (wireguard.nix).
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
}
