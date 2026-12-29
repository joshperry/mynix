{ lib, buildGoModule, fetchFromGitHub }:

# WireGuard packet relay: forwards stock WireGuard between peers by session
# index, never decrypting. Used as the wg-mesh fallback relay on liver.
#
# Our fork's nuketown branch, v0.3.1 plus:
#   - Go 1.27 and current golang.org/x dependencies;
#   - --allow-file, re-read on SIGHUP without dropping relayed sessions;
#   - directed forwarding: handshake initiations go to their recipient's
#     learned address instead of to every connected host
#     (modules/networking/README.md, "The relay (wpex)").
buildGoModule rec {
  pname = "wpex";
  version = "0.3.1-unstable-2026-12-29";

  src = fetchFromGitHub {
    owner = "nuketownada";
    repo = "wpex";
    rev = "c6b0b7704e5cfae0b5c387c4f984c8b740e4a8e1";  # nuketown
    hash = "sha256-0Gk9muUxBJbYjYc81FG4owtnL1oKyHuJhSvKQ4aV2mM=";
  };

  vendorHash = "sha256-zYaLG/pjakM5OKhWVIfH3ZHsTpZsRxCUlcmReJv0X/g=";

  ldflags = [ "-s" "-w" "-X main.version=${version}" ];

  meta = {
    description = "Relay for stock WireGuard that forwards by session index without decrypting";
    homepage = "https://github.com/nuketownada/wpex";
    license = lib.licenses.gpl3Only;
    mainProgram = "wpex";
    platforms = lib.platforms.linux;
  };
}
