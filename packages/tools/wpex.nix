{ lib, buildGoModule, fetchFromGitHub }:

# WireGuard packet relay: forwards stock WireGuard between peers by session
# index, never decrypting. Used as the wg-mesh fallback relay on liver.
buildGoModule rec {
  pname = "wpex";
  version = "0.3.1";

  src = fetchFromGitHub {
    owner = "weiiwang01";
    repo = "wpex";
    rev = "v${version}";
    hash = "sha256-0egtg69hgj2cJPHzcWh8OpcZkh2gvgIGQ+ZxMJST+yc=";
  };

  vendorHash = "sha256-3ZzTXrLaiass1zSgxjLS7SHnkST6lJW/0mHfy/MS+q0=";

  ldflags = [ "-s" "-w" "-X main.version=${version}" ];

  meta = {
    description = "Relay for stock WireGuard that forwards by session index without decrypting";
    homepage = "https://github.com/weiiwang01/wpex";
    license = lib.licenses.gpl3Only;
    mainProgram = "wpex";
    platforms = lib.platforms.linux;
  };
}
