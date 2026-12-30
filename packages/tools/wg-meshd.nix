{ lib, buildGoModule, fetchFromGitHub }:

# The wg-mesh watcher as one Go daemon (modules/networking/wg-mesh.nix,
# watcher = "go"): wgctrl, avahi over D-Bus, netlink, raw ICMP.
buildGoModule rec {
  pname = "wg-meshd";
  version = "0-unstable-2026-12-29";

  src = fetchFromGitHub {
    owner = "nuketownada";
    repo = "wg-meshd";
    rev = "d2f34e682c78b17bcb7ffe5e9cda4de60267678c";
    hash = "sha256-BVdB7HfjntLFVzLL0uGps49QUC4sZW3pneBPutIr1qw=";
  };

  vendorHash = "sha256-gJsdHh9Ej/lA9Nb/4RZ9TZPfHFDweW4sNzFug+B8LPU=";

  # getaddrinfo/nsswitch for the relay's name, as getent does: the Go
  # resolver caches /etc/hosts and skips NSS modules.
  tags = [ "netcgo" ];
  ldflags = [ "-s" "-w" "-X main.version=${version}" ];

  postInstall = ''
    ln -s wg-meshd $out/bin/wg-mesh-recheck
  '';

  meta = {
    description = "Watcher for a kernel WireGuard mesh: LAN paths by mDNS, wpex relay fallback";
    homepage = "https://github.com/nuketownada/wg-meshd";
    license = lib.licenses.agpl3Only;
    mainProgram = "wg-meshd";
    platforms = lib.platforms.linux;
  };
}
