{ lib, buildGoModule, fetchFromGitHub }:

# WireGuard packet relay: forwards stock WireGuard between peers by session
# index, never decrypting. Used as the wg-mesh fallback relay on liver.
#
# Our fork's directed-forwarding branch (v0.3.1 + one commit): handshake
# initiations go to their recipient's learned address instead of to every
# connected host (modules/networking/README.md, "The relay (wpex)").
buildGoModule rec {
  pname = "wpex";
  version = "0.3.1-unstable-2026-12-29";

  src = fetchFromGitHub {
    owner = "nuketownada";
    repo = "wpex";
    rev = "2addd78714a1ebfb9f8ce2ac5d9d05723a51ef09";  # directed-forwarding
    hash = "sha256-xJG3GdtjACNpffXCKqmOxAM9KuymPkfWrY7za021128=";
  };

  vendorHash = "sha256-3ZzTXrLaiass1zSgxjLS7SHnkST6lJW/0mHfy/MS+q0=";

  ldflags = [ "-s" "-w" "-X main.version=${version}" ];

  meta = {
    description = "Relay for stock WireGuard that forwards by session index without decrypting";
    homepage = "https://github.com/nuketownada/wpex";
    license = lib.licenses.gpl3Only;
    mainProgram = "wpex";
    platforms = lib.platforms.linux;
  };
}
