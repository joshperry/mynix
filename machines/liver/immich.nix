{ config, pkgs, lib, ... }:

# Immich at photos.6bit.com (the *.6bit.com DNS and cert already cover it).
#
# Media (/var/lib/immich) and the database (/var/lib/postgresql) are bind
# mounts from subvolumes on the data volume (data-volume.nix), so btrbk
# snapshots them and kago pulls them.
#
# Liver has 8G of RAM and 4 vCPUs (resized from 4G/2 on 2026-12-21, when an
# upload thrashed it) and also runs mail. The immich slice is
# capped so a busy import or the ML models get throttled and, at worst,
# OOM-killed inside the slice instead of taking postfix/dovecot with them.
{
  services.immich = {
    enable = true;
    # Only nginx talks to it.
    host = "127.0.0.1";
    machine-learning.environment = {
      # Unload models after 5 idle minutes (the default, made explicit: it's
      # what keeps ML from holding ~1.5G between jobs).
      MACHINE_LEARNING_MODEL_TTL = "300";
    };
  };

  # Immich's first database; nothing else on liver uses postgres.
  services.postgresql.package = pkgs.postgresql_17;

  systemd.slices.system-immich.sliceConfig = {
    MemoryHigh = "3500M";
    MemoryMax = "4G";
    CPUWeight = 50;
    IOWeight = 50;
  };

  services.nginx.virtualHosts."photos.6bit.com" = {
    forceSSL = true;
    useACMEHost = "6bit.com";
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString config.services.immich.port}";
      proxyWebsockets = true;
      extraConfig = ''
        client_max_body_size 50000M;
        # Stream uploads straight to immich instead of spooling the whole
        # body to /var/cache/nginx (root disk) first and replaying it after
        # the client finishes; that replay counted against immich-go's
        # whole-request client timeout on large videos.
        proxy_request_buffering off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        send_timeout 600s;
      '';
    };
  };
}
