{ pkgs, lib, ... }: {

  # Enable flakes and the future of `$ nix`
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # NixOS turns cups-browsed on wherever avahi and printing both are; no
  # host here wants network printer auto-discovery, and it was the entry
  # point of the 2024 CUPS RCE chain. A host can still enable it.
  services.printing.browsed.enable = lib.mkDefault false;

  environment.systemPackages = with pkgs; [
    at-spi2-core
    cifs-utils
    ethtool
    gdb
    glances
    gnupg
    htop
    jq
    lshw
    libnotify
    lzop
    nvd
    pciutils
    pv
    wget
    unzip
    usbutils
    yq
    zip
  ];
}
