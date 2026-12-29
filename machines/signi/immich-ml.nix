{ config, pkgs, lib, ... }:

# Immich machine learning on signi's GPU, on demand for liver's big imports
# (liver's CPU ML handles the trickle otherwise). Nothing here starts on
# boot:
#
#   sudo systemctl start immich-ml
#   sudo systemctl stop immich-ml
#
# On liver, Admin → Machine Learning → URLs (set once, leave it): put
# http://signi.mesh.internal:3003 first and keep http://localhost:3003
# (liver's own ML) second. Immich health-checks the list, so whenever this
# isn't running (or signi is away) it falls back to liver by itself.
#
# Traffic: per asset, the ~376K preview JPEG is POSTed once per task (CLIP,
# faces, OCR), ~1.1M liver→signi. The replies are small embedding JSON.
#
# Transport: the WireGuard mesh (signi.mesh.internal, 10.101.0.3). Until
# 2026-12-28 this was its own tunnel into liver's old wg0 hub. The first version used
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
# (several GB) and the model cache live on /persist.
# Pulls stage layers in $TMPDIR (default /var/tmp, also on the tmpfs, which
# filled up on the first try), so that goes to /persist too.
# To remove it: drop this file and `rm -rf /persist/immich-ml`.
let
  image = "ghcr.io/immich-app/immich-machine-learning:v${pkgs.immich.version}-cuda";
  state = "/persist/immich-ml";
  podman = "${config.virtualisation.podman.package}/bin/podman"
    + " --root ${state}/storage --runroot /run/immich-ml";
  meshIf = config.mynix.wgMesh.interface;
  meshIp = config.mynix.wgMesh.hosts.signi.ip;
in
{
  # CDI spec (/var/run/cdi) so podman can pass the GPU with --device nvidia.com/gpu=all.
  hardware.nvidia-container-toolkit.enable = true;

  # The ML port is published only on the mesh address; let liver in.
  networking.firewall.interfaces.${meshIf}.allowedTCPPorts = [ 3003 ];

  systemd.tmpfiles.rules = [
    "d ${state}/cache 0755 root root -"
    "d ${state}/tmp 0700 root root -"
  ];

  systemd.services.immich-ml = {
    description = "Immich machine learning (CUDA container) for liver";
    requires = [ "wireguard-${meshIf}.service" ];
    after = [
      "wireguard-${meshIf}.service"
      "nvidia-container-toolkit-cdi-generator.service"
    ];
    environment.TMPDIR = "${state}/tmp";
    serviceConfig = {
      ExecStartPre = "-${podman} rm -f immich-ml";
      # The first start pulls the image (several GB), so it takes a while.
      ExecStart = lib.concatStringsSep " " [
        "${podman} run --rm --name immich-ml"
        "--device nvidia.com/gpu=all"
        "-p ${meshIp}:3003:3003"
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
