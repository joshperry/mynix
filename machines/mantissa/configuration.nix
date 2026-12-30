({ pkgs, lib, ... }: {
  imports = [
    ./hardware-configuration.nix
    ./disks.nix
    ../../profiles/graphical.nix
  ];

  system.stateVersion = "23.11";

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.blacklistedKernelModules = [ "nouveau" "nvidia" ];

  # Impermanence mappings
  environment.persistence."/persist" = {
    hideMounts = true;
    directories = [
      "/root"
      "/var/cache/nix"
      "/var/log"
      "/var/lib/bluetooth"
      "/var/lib/fprint"
      "/var/lib/nixos"
      "/var/lib/systemd/coredump"
      "/etc/NetworkManager/system-connections"
    ];
    files = [
      "/etc/machine-id"
      "/etc/ssh/ssh_host_ed25519_key.pub"
      "/etc/ssh/ssh_host_ed25519_key"
      "/etc/ssh/ssh_host_rsa_key.pub"
      "/etc/ssh/ssh_host_rsa_key"
    ];
  };

  # /tmp gets its own tmpfs so filling it can't fill the (tmpfs) root.
  boot.tmp = {
    useTmpfs = true;
    tmpfsSize = "8G";
  };

  # The TPM (Nuvoton, TIS) doesn't answer tpm_tis's probe 1.5s into boot
  # ("probe with driver tpm_tis failed with error -1"); binding it again
  # after boot works. tpm_tis is built in, so retry the bind here, before
  # tpm2.target and anything that wants /dev/tpm0 (systemd-creds: libvirt's
  # secret key).
  #
  # The initrd would still wait for /dev/tpm0 until it timed out; nothing
  # there uses the TPM, so don't wait for it at all. In stage 2 the rebind
  # below is ordered before sysinit.target, so TPM users still come after.
  boot.kernelParams = [ "systemd.tpm2_wait=0" ];
  systemd.services.tpm-tis-reprobe = {
    description = "Probe the TPM again after tpm_tis gave up on it at boot";
    wantedBy = [ "sysinit.target" ];
    before = [ "sysinit.target" "tpm2.target" ];
    after = [ "systemd-udevd.service" ];
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathExists = [ "/sys/bus/platform/devices/MSFT0101:00" "!/sys/bus/platform/devices/MSFT0101:00/driver" ];
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      for i in $(seq 1 30); do
        if echo MSFT0101:00 > /sys/bus/platform/drivers/tpm_tis/bind 2>/dev/null; then
          echo "TPM bound on attempt $i"
          exit 0
        fi
        sleep 1
      done
      echo "tpm_tis still can't probe the TPM after 30 tries" >&2
      exit 1
    '';
  };

  # / is a 2G tmpfs: build in the persisted /var/cache/nix, not /tmp
  systemd.services.nix-daemon = {
    environment.TMPDIR = "/var/cache/nix";
    serviceConfig.CacheDirectory = "nix";
  };

  # Read the host key from /persist directly: impermanence's /etc/ssh links
  # are made by an activation script that isn't ordered before sops-nix's.
  sops = {
    defaultSopsFile = ../../secrets/mantissa.yaml;
    age.sshKeyPaths = [ "/persist/etc/ssh/ssh_host_ed25519_key" ];
    secrets.dummy = { };
  };

  security.polkit.enable = true;

  networking.hostName = "mantissa"; # Define your hostname.
  networking.networkmanager.enable = true;
  # Open ports in the firewall.
  networking.firewall.enable = true;
  networking.firewall.allowedUDPPorts = [
    32410 32412 32413 32414
  ];

  # Set your time zone.
  time.timeZone = "MST7MDT";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";

  environment.systemPackages = with pkgs; [
    firefox
    irssi
    pcsclite
    plex-mpv-shim
    spice
    saleae-logic-2
    xclip
    yubikey-personalization
    mynix.xss-lock-hinted
  ];

  users.users.josh = {
    uid = 1000;
    group = "josh";
    initialHashedPassword = "$6$rounds=3000000$plps8mAYoxl.ngM7$UICj9iFn3SvWEBmD6Zsv0pWu8fru2jGNqvXazc7BjM9CJJxCna.du8yytejQeAL9yjQ.943AXyv8fjgSxOX.4.";
    isNormalUser = true;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICsPaFplk95wdbZnGF9q1LnQUKy36Lh+4dSHyFJwMeUK josh@6bit.com"
    ];
    extraGroups = [
      "wheel"     # Enable ‘sudo’ for the user.
      "plugdev"   # Access to usb devices
      "dialout"   # Access to serials ports
      "wireshark" # Access to packet capture
      "libvirtd"  # virtmanager
      "video"     # backlight et al
    ];
  };

  users.groups.josh = {
   gid = 1000;
  };

  # ada (signi's agent) for testing the mesh here directly. She reaches
  # mantissa over the mesh only: sshd's port opens on mesh0 alone, never on
  # whatever network mantissa has joined.
  users.users.ada = {
    uid = 1100;
    group = "ada";
    isNormalUser = true;
    hashedPassword = "!";
    # Packet capture through the dumpcap wrapper, for mesh debugging
    extraGroups = [ "wireshark" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH4wKwiX1fnwB/U4Mc7JT4ddMExopexk0DUSd7Du12Sp ada@signi"
    ];
  };
  users.groups.ada = { gid = 1100; };
  networking.firewall.interfaces.mesh0.allowedTCPPorts = [ 22 ];

  # Deploying (switch, profile, importing closures built on signi) is
  # root-equivalent, as on kago and mino. The rest is read-only state plus
  # the two Wi-Fi networks for failover tests: the phone tether (mars) and
  # the LAN.
  nix.settings.trusted-users = [ "root" "josh" "ada" ];
  security.sudo.extraRules = [{
    users = [ "ada" ];
    commands = map (command: { inherit command; options = [ "NOPASSWD" ]; }) [
      "/nix/store/*/bin/switch-to-configuration"
      "/run/current-system/sw/bin/nix-env"
      "/run/current-system/sw/bin/journalctl"
      "/run/current-system/sw/bin/wg show *"
      "/run/current-system/sw/bin/wg-mesh-recheck"
      "/run/current-system/sw/bin/nmcli connection up mars"
      "/run/current-system/sw/bin/nmcli connection up pretty\\ fly\\ for\\ a\\ wifi"
    ];
  }];

  ###
  # Which unfree packages to allow
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (pkgs.lib.getName pkg) [
    "discord"
    "discord-unwrapped"
    "joypixels"
    "resilio-sync"
    "saleae-logic"
    "saleae-logic-2"
  ];

  nixpkgs.config.joypixels.acceptLicense = true;

  #nixpkgs.overlays = [
  #  (final: prev: {
  #    steam = prev.steam.override {
  #      extraPkgs = pkgs': with pkgs'; [
  #        qt5.qtbase
  #        audit
  #        libsForQt5.qt5.qtmultimedia
  #      ];
  #    };
  #  })
  #];

  programs.gnupg.agent = {
    enable = true;
    enableSSHSupport = true;
  };

  programs.thunar.plugins = with pkgs; [
    thunar-archive-plugin
    thunar-volman
  ];

  programs.wireshark = {
    enable = true;
    package = pkgs.wireshark;
  };

  programs.virt-manager = {
    enable = true;
  };

  ###
  # Hardware
  #services.pulseaudio.enable = true;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
  };

  hardware.acpilight.enable = true;

  services.actkbd = {
    enable = true;
    bindings = [
      { keys = [ 224 ]; events = [ "key" ]; command = "${lib.getExe pkgs.acpilight} -dec 10"; }
      { keys = [ 225 ]; events = [ "key" ]; command = "${lib.getExe pkgs.acpilight} -inc 10"; }
    ];
  };

  # OpenGL
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver
      intel-vaapi-driver
      libva-vdpau-driver
      libvdpau-va-gl
    ];
  };

  hardware.saleae-logic = {
    enable = true;
  };

  environment.sessionVariables = {
    LIBVA_DRIVER_NAME = "iHD";
  };
  ## Modeset driver plz
  #hardware.nvidia.modesetting.enable = true;

  ###
  # X11 windowing system.
  services.xserver = {
    enable = true;

    videoDrivers = [ "modesetting" ];

    desktopManager = {
      xterm.enable = false;
    };

    displayManager = {
      setupCommands = ''
        ${pkgs.xrandr}/bin/xrandr --output eDP-1 --mode 1920x1080 --pos 0x0 --rotate normal --primary
      '';
    };

    xkb = {
      # map caps to escape.
      options = "caps:escape";
    };

    windowManager.i3 = {
      enable = true;
      package = pkgs.i3;
      extraPackages = with pkgs; [
        dmenu
        dunst
        i3status
        i3lock
        i3lock-color
        i3blocks
      ];
    };
  };

  fonts = {
    enableDefaultPackages = true;
    packages = with pkgs; [
      powerline-symbols
      joypixels
      inconsolata
      font-awesome
      nerd-fonts.sauce-code-pro
    ];
    fontconfig = {
      antialias = true;
      cache32Bit = true;
      hinting.enable = true;
      hinting.autohint = true;
      defaultFonts = {
        monospace = [ "SauceCodePro Nerd Font Mono Regular" ];
      };
    };
  };

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;

  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "hexnet-udev-rules";
      text = ''
        SUBSYSTEM=="usb", ATTR{idVendor}=="0483", ATTR{idProduct}=="a0cb", MODE="0666"
      '';
      destination = "/lib/udev/rules.d/20-hexnet.rules";
    })
  ];

  ###
  # SERVICES
  systemd = {
    user.services.polkit-gnome-authentication-agent-1 = {
      description = "polkit-gnome-authentication-agent-1";
      wantedBy = [ "graphical-session.target" ];
      wants = [ "graphical-session.target" ];
      after = [ "graphical-session.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1";
        Restart = "on-failure";
        RestartSec = 1;
        TimeoutStopSec = 10;
      };
    };
  };

  virtualisation = {
    libvirtd = {
      enable = true;
    };

    spiceUSBRedirection.enable = true;

    podman = {
      enable = true;

      # Create a `docker` alias for podman, to use it as a drop-in replacement
      dockerCompat = true;

      # Required for containers under podman-compose to be able to talk to each other.
      defaultNetwork.settings.dns_enabled = true;
    };
  };

  # smartcard
  services.pcscd.enable = true;

  # Firmware updates from LVFS (BIOS, dbx); also installs the EFI capsule
  # helper that applies them on reboot.
  services.fwupd.enable = true;

  # WireGuard mesh (modules/networking/wg-mesh.nix). / is tmpfs, so the
  # key lives on /persist.
  mynix.wgMesh = {
    enable = true;
    stateDir = "/persist/var/lib/wireguard";
    # Pilot for wg-meshd (2026-12-29): the host that roams.
    watcher = "go";
  };
  # Thunar services
  services.gvfs.enable = true;
  services.tumbler.enable = true; 

  # Resilio Sync
#  services.resilio = {
#    enable = true;
#    checkForUpdates = false;
#    directoryRoot = "/mnt/guiltyspark/sync";
#    storagePath = "/mnt/guiltyspark/sync/db";
#    enableWebUI = true;
#    httpListenAddr = "127.0.0.1";
#    httpLogin = "admin";
#    httpPass = "admin1234";
#    listeningPort = 55555;
#    useUpnp = false;
#  };

  services.openssh = {
    enable = true;
    openFirewall = false;
    # Only the keys persisted above. 26.11 adds an ML-DSA one by default, which
    # would be regenerated on every boot.
    hostKeys = [
      { type = "rsa"; bits = 4096; path = "/etc/ssh/ssh_host_rsa_key"; }
      { type = "ed25519"; path = "/etc/ssh/ssh_host_ed25519_key"; }
    ];
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AuthenticationMethods = "publickey";
      AllowUsers = [ "josh" "ada" ];
      X11Forwarding = false;
    };
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
    settings = {
      server.domain-name = "local";
      publish = {
        disable-publishing = false;
        publish-domain = true;
        publish-addresses = true;
        publish-workstation = true;
      };
    };
  };

  services.displayManager = {
    defaultSession = "none+i3";
  };

  ###
  # Users
  users.mutableUsers = false;

  users.users.root = {
    hashedPassword = "!"; # Disable the root password
  };

  users.groups.plugdev = {
  };
})
