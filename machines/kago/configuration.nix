{ config, pkgs, lib, ... }:
# kago: TerraMaster F5-221 NAS, migrated from TOS 4.2 keeping the TOS data
# volume in place. Research, install and cutover steps: readme.md.
{
  imports = [
    ./hardware-configuration.nix
    ./fan.nix
    ./backup.nix
    ./beep.nix
    ./health.nix
    ./notify.nix
    ./webdav.nix
    ./filmroll.nix
    ./wireguard.nix
    ./liver-backup.nix
    ./camtls.nix  # TEMP
    ../../profiles/server.nix
  ];

  # Boot: BIOS (boot order locked, boots the disks) -> TOS's GRUB in the disks'
  # MBR, config on sdX1 -> /boot on md9. The internal USB flash has the same
  # TOS GRUB. NixOS only maintains grub.cfg and the kernels on /boot and never
  # installs GRUB itself; the TOS GRUBs get a config that hands over to ours.
  boot.loader.grub = {
    enable = true;
    devices = [ "nodev" ];
    copyKernels = true;
    configurationLimit = 10;  # /boot (md9) is 1.9G
    # TOS-era GRUBs load our grub.cfg; keep it to plain text.
    splashImage = null;
    # Keep the TOS GRUBs' configs pointed at ours (original kept as grub.cfg.tos).
    extraInstallCommands = let
      handover = ./usbflash-grub.cfg;
      tosBoot = [
        "/dev/disk/by-id/ata-ST14000NM0018-2H4101_ZHZ680TR-part1"
        "/dev/disk/by-id/ata-ST14000NM0018-2H4101_ZHZ63P8S-part1"
        "/dev/disk/by-id/ata-ST14000NM0018-2H4101_ZHZ5JXXZ-part1"
        "/dev/disk/by-label/UTOSBOOT-X86-S64"  # internal USB flash
      ];
    in ''
      for dev in ${lib.concatStringsSep " " tosBoot}; do
        [ -b "$dev" ] || { echo "kago: $dev missing, skipping"; continue; }
        m=$(${pkgs.coreutils}/bin/mktemp -d)
        ${pkgs.util-linux}/bin/mount "$dev" "$m"
        for cfg in "$m/boot/grub/grub.cfg" "$m/boot/grub2/grub.cfg"; do
          [ -e "$cfg" ] || continue
          if ! ${pkgs.diffutils}/bin/cmp -s ${handover} "$cfg"; then
            # back up only TOS's own config, not an earlier hand-over version
            ${pkgs.gnugrep}/bin/grep -q '^# kago:' "$cfg" || [ -e "$cfg.tos" ] \
              || ${pkgs.coreutils}/bin/cp -a "$cfg" "$cfg.tos"
            ${pkgs.coreutils}/bin/install -m 644 ${handover} "$cfg"
            echo "kago: wrote hand-over grub.cfg to $dev"
          fi
        done
        ${pkgs.util-linux}/bin/umount "$m"
        ${pkgs.coreutils}/bin/rmdir "$m"
      done
    '';
  };

  networking.hostName = "kago";

  time.timeZone = "MST7MDT";
  i18n.defaultLocale = "en_US.UTF-8";

  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
    "plexmediaserver"
  ];

  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      # janus has a password for vsftpd; keyboard-interactive would let it
      # through PAM here (no shell, but port forwarding).
      DenyUsers = [ "janus" ];
    };
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    settings.publish = {
      disable-publishing = false;
      publish-addresses = true;
    };
  };

  # Users. TOS ids (josh 2, janus 5, ada 7, plex 5555, groups admin 3 /
  # allusers 4) are remapped on the data volume during install (readme:
  # Ownership); gid 4 is messagebus on NixOS.
  users.mutableUsers = false;

  users.groups.nas = { gid = 2000; };  # replaces TOS admin (3) + allusers (4)

  users.users.josh = {
    uid = 1000;
    group = "josh";
    initialHashedPassword = "$6$rounds=3000000$plps8mAYoxl.ngM7$UICj9iFn3SvWEBmD6Zsv0pWu8fru2jGNqvXazc7BjM9CJJxCna.du8yytejQeAL9yjQ.943AXyv8fjgSxOX.4.";
    isNormalUser = true;
    extraGroups = [ "wheel" "nas" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICsPaFplk95wdbZnGF9q1LnQUKy36Lh+4dSHyFJwMeUK josh@6bit.com"
    ];
  };
  users.groups.josh = { gid = 1000; };

  # User for camera FTP uploads
  users.users.janus = {
    uid = 1001;
    isSystemUser = true;
    group = "josh";
    home = "/mnt/md0/media/pic/camftp";
    hashedPassword = "$6$rounds=1000$5flamcsM56NEpe2B$/yJpl9bjaMI43fDXR3G9pvxOxT4z8zrtQYazoWyUIZfHOmjthzqwrVdTQUMfGFmtUWW4n0948JOF0lmz6L0JH/";
  };
  users.groups.janus = { gid = 1001; };

  users.users.ada = {
    uid = 1100;
    group = "ada";
    isNormalUser = true;
    hashedPassword = "!";
    # wireshark: packet capture through the dumpcap wrapper (capture only,
    # unlike a sudo rule for tcpdump, whose -w/-z would be root-equivalent)
    extraGroups = [ "nas" "wireshark" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH4wKwiX1fnwB/U4Mc7JT4ddMExopexk0DUSd7Du12Sp ada@signi"
    ];
  };
  users.groups.ada = { gid = 1100; };

  # 2G RAM: systems are built on signi and copied over (deploysys), so the
  # deploying user must be able to import unsigned paths. Scoped sudo is
  # enough for ada to deploy.
  nix.settings = {
    trusted-users = [ "josh" "ada" ];
    substituters = [
      "http://signi.lan:5000"
    ];
    trusted-public-keys = [
      "signi-cache-1:jNElURVyv2J4MECvV37vfGYtPn0sdIW3JbS3a7mfIhw="
    ];
  };
  programs.wireshark.enable = true;

  security.sudo.extraRules = [{
    users = [ "ada" ];
    commands = [
      { command = "/nix/store/*/bin/switch-to-configuration"; options = [ "NOPASSWD" ]; }
      { command = "/run/current-system/sw/bin/nix-env"; options = [ "NOPASSWD" ]; }
      { command = "/run/current-system/sw/bin/journalctl"; options = [ "NOPASSWD" ]; }
      { command = "/run/current-system/sw/bin/systemctl reboot"; options = [ "NOPASSWD" ]; }
      # Read-only mesh state, as on mantissa
      { command = "/run/current-system/sw/bin/wg show *"; options = [ "NOPASSWD" ]; }
    ];
  }];

  environment.systemPackages = with pkgs; [
    acl
    btrfs-progs
    lm_sensors
    mdadm
    smartmontools
  ];

  # Web status page in place of the TOS UI (log in as josh).
  services.cockpit = {
    enable = true;
    port = 9090;
    openFirewall = true;
    # Cockpit rejects the session WebSocket unless the browser Origin is listed;
    # mkForce because the module hardcodes only localhost.
    settings.WebService.Origins = lib.mkForce "https://kago.local:9090 https://localhost:9090";
  };

  # Shares, as configured on TOS (smb.conf). Passwords are imported from TOS's
  # smbpasswd into tdbsam during install (readme).
  services.samba = {
    enable = true;
    openFirewall = true;
    nmbd.enable = true;
    settings = let
      share = path: users: {
        inherit path;
        browseable = "yes";
        writeable = "yes";
        "inherit permissions" = "yes";
        "valid users" = users;
        "write list" = users;
      };
      recycle = {
        "vfs objects" = "recycle";
        "recycle:repository" = "./#recycle";
        "recycle:keeptree" = "yes";
        "recycle:versions" = "yes";
        "recycle:directory_mode" = "0777";
        "recycle:exclude_dir" = "#recycle";
      };
    in {
      global = {
        "workgroup" = "WORKGROUP";
        "server string" = "kago";
        "netbios name" = "kago";
        "security" = "user";
        "passdb backend" = "tdbsam";
        "map to guest" = "never";
        "fruit:aapl" = "yes";
      };
      public = share "/mnt/md0/public" "josh";
      appdata = share "/mnt/md0/appdata" "josh";
      media = share "/mnt/md0/media" "josh" // recycle;
      bu = share "/mnt/md0/bu" "josh" // recycle;
    };
  };
  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
  };

  ## FTP Setup
  networking.firewall.allowedTCPPorts = [ 21 ];
  networking.firewall.allowedTCPPortRanges = [
    # vsftpd pasv ports
    { from = 51000; to = 51009; }
  ];

  services.vsftpd = {
    enable = true;
    localUsers = true;
    chrootlocalUser = true;
    writeEnable = true;
    allowWriteableChroot = true;
    userlistEnable = true;
    userlist = [
      "janus"
    ];
    # Explicit FTPS (Sony "Secure Protocol") with the ECDSA kago.6bit.com cert
    # from webdav.nix; vsftpd reads it as root. Needs a7C firmware >= 2.03:
    # 1.0 offered only RSA/DHE-RSA suites and RSA signatures ("no shared
    # cipher"); 2.03 offers ECDHE-ECDSA, P-256/384 and ECDSA signatures.
    rsaCertFile = "/var/lib/acme/kago.6bit.com/fullchain.pem";
    rsaKeyFile = "/var/lib/acme/kago.6bit.com/key.pem";
    ssl_tlsv1 = false;  # TLS 1.0; 1.2 and 1.3 stay on
    forceLocalLoginsSSL = true;
    forceLocalDataSSL = true;
    extraConfig = ''
      # TLS 1.2 suites (vsftpd's default is DES-CBC3-SHA only): forward-secret
      # AEAD only. The camera (fw 2.03) picks ECDHE-ECDSA-AES256-GCM-SHA384.
      ssl_ciphers=ECDHE+AESGCM:ECDHE+CHACHA20
      # Embedded FTPS clients often don't reuse the control session's TLS
      # session on data connections.
      require_ssl_reuse=NO
      # Upload-only allowlist (no APPE/DELE/RNFR/SITE/RETR...). If the
      # camera needs another command, log_ftp_protocol shows it in the journal.
      cmds_allowed=AUTH,PBSZ,PROT,USER,PASS,SYST,FEAT,OPTS,TYPE,PWD,CWD,CDUP,PASV,EPSV,PORT,EPRT,STOR,LIST,NLST,SIZE,MDTM,NOOP,QUIT
      chmod_enable=NO
      delete_failed_uploads=YES
      download_enable=NO
      hide_ids=YES
      log_ftp_protocol=YES
      pasv_min_port=51000
      pasv_max_port=51009
    '';
  };
  # The vsftpd module only defines its PAM service for virtual users; without
  # one, logins fall through to pam.d/other (warn + deny).
  security.pam.services.vsftpd = { };
  security.acme.certs."kago.6bit.com".reloadServices = [ "vsftpd.service" ];
  # acme-kago.6bit.com puts a placeholder cert in place until the first order.
  systemd.services.vsftpd = {
    wants = [ "acme-kago.6bit.com.service" ];
    after = [ "acme-kago.6bit.com.service" ];
  };

  # Existing library, metadata and preferences from TOS (/home/plex there).
  # Reached via the top-level mount: the plex unit has ProtectHome, which hides
  # /home (the User subvolume) from it.
  services.plex = {
    enable = true;
    openFirewall = true;
    dataDir = "/mnt/md0/User/plex/Library/Application Support";
  };
  users.users.plex.extraGroups = [ "nas" ];

  services.transmission = {
    enable = true;
    openRPCPort = true;
    openPeerPorts = true;
    settings = {
      download-dir = "/mnt/md0/public";
      incomplete-dir-enabled = false;
      watch-dir = "/mnt/md0/public/rssseeds";
      watch-dir-enabled = true;
      # "::" listens on IPv6 and IPv4; "0.0.0.0" is v4-only, and
      # kago.local resolves to v6 addresses that browsers don't fall
      # back from.
      rpc-bind-address = "::";
      rpc-port = 9091;
      rpc-whitelist-enabled = false;
      rpc-host-whitelist-enabled = true;
      rpc-host-whitelist = "kago.local,kago.lan";
      rpc-authentication-required = false;
      peer-port = 64622;
      ratio-limit = 2;
      ratio-limit-enabled = true;
      speed-limit-up = 100;
      speed-limit-up-enabled = true;
      umask = "022";
    };
  };
  users.users.transmission.extraGroups = [ "nas" ];
  # The unit is chrooted with ProtectSystem=strict and only binds
  # download-dir read-write; torrents saved straight into the media tree
  # fail with EROFS without this.
  systemd.services.transmission.serviceConfig.BindPaths = [ "/mnt/md0/media" ];

  system.stateVersion = "26.05";
}
