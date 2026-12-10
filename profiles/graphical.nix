{ pkgs, ... }: {
  imports = [
    ./common.nix
  ];

  programs.gnupg.agent.pinentryPackage = pkgs.pinentry-qt;

  security.pam.services.i3lock.enable = true;
  services.upower.enable = true;

  environment.systemPackages = with pkgs; [
    upower
  ];
}
