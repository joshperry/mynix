{ lib, buildGoModule, fetchFromGitHub }:

# The wg-mesh watcher as one Go daemon (modules/networking/wg-mesh.nix,
# watcher = "go"): wgctrl, avahi over D-Bus, netlink, raw ICMP.
buildGoModule rec {
  pname = "wg-meshd";
  version = "0-unstable-2026-12-29";

  src = fetchFromGitHub {
    owner = "nuketownada";
    repo = "wg-meshd";
    rev = "605db74ea38f0ed2c0d574058c1fb9789923629f";
    hash = "sha256-HbgqTJWJj1n0ov6hmGoaSbcnj4AHkOMmMwY9J8W/p9c=";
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
