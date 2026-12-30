{ lib, buildGoModule, fetchFromGitHub }:

# The wg-mesh watcher as one Go daemon (modules/networking/wg-mesh.nix,
# watcher = "go"): wgctrl, avahi over D-Bus, netlink, raw ICMP.
buildGoModule rec {
  pname = "wg-meshd";
  version = "0-unstable-2026-12-29";

  src = fetchFromGitHub {
    owner = "nuketownada";
    repo = "wg-meshd";
    rev = "42e92c944b9edc9888436af153262aeee10b3be7";
    hash = "sha256-jLO09SGq20gnghghpqF/xynzaM6zEfOmRnsfP3Si+FY=";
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
