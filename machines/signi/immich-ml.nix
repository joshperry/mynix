{ config, pkgs, lib, ... }:

# TEMP: run immich machine learning on signi's GPU for liver's bulk import,
# then go back to liver's CPU ML. Nothing here starts on boot:
#
#   sudo systemctl start immich-ml     # WireGuard link to liver + container
#   sudo systemctl stop immich-ml      # both down
#
# On liver, Admin → Machine Learning → URLs: put http://10.100.0.3:3003 first
# and keep http://localhost:3003 (liver's own ML) second. Immich health-checks
# the list, so when signi is away it falls back to liver by itself.
#
# Traffic: per asset, the ~376K preview JPEG is POSTed once per task (CLIP,
# faces, OCR), ~1.1M liver→signi. The replies are small embedding JSON.
#
# Transport: signi joins liver's WireGuard hub (machines/liver/wireguard.nix)
# as 10.100.0.3, dialing out through Starlink's CGNAT. The first version used
# an SSH reverse tunnel; all requests then shared one TCP stream, which over
# Starlink managed ~8 Mbit/s under load with 8-15s head-of-line stalls, while
# the GPU answered in 0.02s. Over WireGuard each HTTP connection is its own
# TCP flow (8 parallel streams measured ~69 Mbit/s).
#
# The upstream CUDA image instead of nixpkgs' immich-machine-learning,
# because that would need onnxruntime built with CUDA (a long local build)
# for a temporary job. The tag follows pkgs.immich, so it matches liver
# as long as both are deployed from the same flake.lock.
#
# / is a 2G tmpfs and /var/lib/containers isn't persisted, so the image
# (several GB), the model cache and the WireGuard key live on /persist.
# Pulls stage layers in $TMPDIR (default /var/tmp, also on the tmpfs, which
# filled up on the first try), so that goes to /persist too.
# To clean up after: drop this file and the signi peer on liver, and
# `rm -rf /persist/immich-ml`.
let
  image = "ghcr.io/immich-app/immich-machine-learning:v${pkgs.immich.version}-cuda";
  state = "/persist/immich-ml";
  podman = "${config.virtualisation.podman.package}/bin/podman"
    + " --root ${state}/storage --runroot /run/immich-ml";
  wgIf = "wg-liver";
  wgIp = "10.100.0.3";
in
{
  # CDI spec (/var/run/cdi) so podman can pass the GPU with --device nvidia.com/gpu=all.
  hardware.nvidia-container-toolkit.enable = true;

  networking.wireguard.interfaces.${wgIf} = {
    ips = [ "${wgIp}/24" ];
    privateKeyFile = "${state}/wg.key";
    generatePrivateKeyFile = true;
    # Public key, readable without root, for liver's peer entry.
    postSetup = "wg show ${wgIf} public-key > ${state}/wg.pub";
    peers = [
      {
        name = "liver";
        publicKey = "jk3916leD4HRLbdGcQBQLePNP0ytHKsLr/r2JqnGL1g=";
        # Only liver; liver doesn't forward between peers anyway.
        allowedIPs = [ "10.100.0.1/32" ];
        endpoint = "6bit.com:51820";
        dynamicEndpointRefreshSeconds = 300;
        # Hold the CGNAT mapping open so liver can reach in.
        persistentKeepalive = 25;
      }
    ];
  };
  # Up only with immich-ml, not at boot.
  systemd.services."wireguard-${wgIf}".wantedBy = lib.mkForce [ ];

  # The ML port is published only on the WireGuard address; let liver in.
  networking.firewall.interfaces.${wgIf}.allowedTCPPorts = [ 3003 ];

  systemd.tmpfiles.rules = [
    "d ${state}/cache 0755 root root -"
    "d ${state}/tmp 0700 root root -"
  ];

  systemd.services.immich-ml = {
    description = "Immich machine learning (CUDA container) for liver";
    requires = [ "wireguard-${wgIf}.service" ];
    after = [
      "wireguard-${wgIf}.service"
      "nvidia-container-toolkit-cdi-generator.service"
    ];
    environment.TMPDIR = "${state}/tmp";
    serviceConfig = {
      ExecStartPre = "-${podman} rm -f immich-ml";
      # The first start pulls the image (several GB), so it takes a while.
      ExecStart = lib.concatStringsSep " " [
        "${podman} run --rm --name immich-ml"
        "--device nvidia.com/gpu=all"
        "-p ${wgIp}:3003:3003"
        # Local testing from signi.
        "-p 127.0.0.1:3003:3003"
        "-v ${state}/cache:/cache"
        # Keep models loaded for the whole run.
        "-e MACHINE_LEARNING_MODEL_TTL=0"
        # The server closes idle connections after 2s, but immich-server's
        # fetch (undici) reuses them for up to 4s. Locally the close is
        # seen at once; across Starlink it takes a round trip, and requests
        # sent on the dying socket fail with "other side closed". Outlast
        # the client so it is always the one that closes.
        "-e MACHINE_LEARNING_HTTP_KEEPALIVE_TIMEOUT_S=60"
        image
      ];
      ExecStop = "${podman} stop -t 10 immich-ml";
      Restart = "on-failure";
      RestartSec = 10;
    };
  };
}
