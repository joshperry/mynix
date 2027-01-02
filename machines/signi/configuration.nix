({ pkgs, config, lib, ... }:
let
  mkUserDefault = lib.mkOverride 999;

  # autorandr treats a closed-lid eDP as absent, so it neither
  # fingerprints nor touches it. On the nvidia-primary spec the panel
  # (eDP-1-1) comes up lit at 0x0 under the Dell; i3 sees two overlapping
  # outputs, treats them as clones and shrinks the bar and windows to
  # 1920x1200. Turn off any lit eDP while the lid is closed. Runs as an
  # autorandr postswitch hook (lid events, via josh's autorandr-lid) and
  # from setupCommands at X start: there the layout already matches
  # `docked`, so autorandr skips the switch and its hooks never run.
  lid-closed-edp-off = pkgs.writeShellScript "lid-closed-edp-off" ''
    if ${pkgs.gnugrep}/bin/grep -qs closed /proc/acpi/button/lid/*/state; then
      for o in $(${pkgs.xrandr}/bin/xrandr | ${pkgs.gawk}/bin/awk '/^eDP[-0-9]* connected( primary)? [0-9]/ {print $1}'); do
        ${pkgs.xrandr}/bin/xrandr --output "$o" --off
      done
    fi
  '';
in {
  imports = [
    ./hardware-configuration.nix
    ./disks.nix
    ../../profiles/graphical.nix
    ./pubsub-push.nix
    ./immich-ml.nix
  ];

  # ── Secrets (sops-nix) ────────────────────────────────────────
  sops = {
    defaultSopsFile = ../../secrets/signi.yaml;
    age.keyFile = "/run/sops-age/keys.txt";
    secrets."kago/credentials" = { };
    secrets."ada/vultr-api-key" = { };
    secrets."ada/openrouter-api-key" = { };
    secrets."backup/luks-key" = { };
    secrets."store-cache-key" = { };
  };

  # ── Nuketown: AI agent framework ──────────────────────────────
  nuketown = {
    enable = true;
    domain = "6bit.com";
    humanUser = "josh";
    btrfsDevice = "38b243a0-c875-4758-8998-cc6c6a4c451e";
    sopsFile = ../../secrets/signi.yaml;

    agents.ada = {
      enable = true;
      uid = 1100;
      role = "software";
      description = ''
        Software collaborator on signi. Works with josh on embedded systems
        (Rotorflight, Betaflight, STM32), NixOS configuration, and web projects.
      '';

      git = {
        name = "Ada";
        email = "ada@6bit.com";
      };

      persist = {
        directories = [
          "projects"
          ".claude"
          ".pi/agent/sessions"
        ];
        files = [
          ".claude.json"
          ".pi/agent/auth.json"
          ".pi/agent/models-store.json"
        ];
      };

      sudo.enable = true;
      portal = {
        enable = true;
        command = "pi --approve";
      };

      daemon = {
        enable = true;
        apiKeySecret = "ada/anthropic-api-key";
        repos = {
          nuketown = { url = "git@github.com:joshperry/nuketown.git"; };
          mynix = { url = "git@github.com:joshperry/mynix.git"; };
        };
        mail = {
          enable = true;
          host = "mail.6bit.com";
          username = "ada@6bit.com";
          passwordSecret = "ada/email-password";
        };
      };

      xmpp = {
        enable = true;
        jid = "ada@6bit.com";
        passwordSecret = "ada/email-password";
      };

      packages = with pkgs; [
        gh vultr-cli ssh-to-age sops mynix.ada-narrator sox
        python3 openssl file dig iproute2 xxd binutils
        mynix.silo
      ];

      secrets.sshKey = "ada/ssh-key";
      secrets.gpgKey = "ada/gpg-key";
      secrets.extraSecrets.email-password = "ada/email-password";
      secrets.extraSecrets.gh-pat = "ada/gh-pat";
      secrets.extraSecrets.vultr-api-key = "ada/vultr-api-key";
      secrets.extraSecrets.openrouter-api-key = "ada/openrouter-api-key";
      secrets.extraSecrets.baseten-api-key = "ada/baseten-api-key";
      secrets.extraSecrets.venus-mqtt-password = "ada/venus-mqtt-password";

      devices = [
        {
          subsystem = "tty";
          action = "add";
          attrs = { idVendor = "0483"; idProduct = "5740"; };
        }
        {
          subsystem = "usb";
          attrs = { product = "STM32  BOOTLOADER"; };
        }
        {
          subsystem = "usb";
          attrs = { product = "DFU in FS Mode"; };
        }
        {
          subsystem = "tty";
          attrs = { idVendor = "303a"; idProduct = "1001"; };
        }
      ];

      claudeCode = {
        enable = true;
        settings = {
          attribution = { commit = ""; pr = ""; };
          voiceEnabled = false;
          # Keep session transcripts indefinitely (default purges after
          # 30 days); ~/.claude is persisted, and old sessions are the
          # only record of design discussions never written to a repo.
          cleanupPeriodDays = 100000;
          env = {
            CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS = "1";
            PULSE_SERVER = "tcp:127.0.0.1:4713";
          };
          permissions = {
            defaultMode = "bypassPermissions";
          };
          hooks = {
            # Refuse Grep/Glob/Bash scans that would walk the kago NAS
            # automounts (see claude-scan-guard.py).
            PreToolUse = [{
              matcher = "Bash|Grep|Glob";
              hooks = [{
                type = "command";
                command = "${pkgs.python3}/bin/python3 -I ${./claude-scan-guard.py}";
                timeout = 5000;
              }];
            }];
            Stop = [{
              hooks = [{
                type = "command";
                command = "/etc/profiles/per-user/ada/bin/ada-worklog";
                timeout = 5000;
              }];
            }];
            PostToolUse = [{
              hooks = [{
                type = "command";
                command = "/etc/profiles/per-user/ada/bin/ada-worklog";
                timeout = 5000;
              }];
            }];
          };
        };
      };

      extraHomeConfig = {
        home.stateVersion = "25.11";

        programs.pi-coding-agent = {
          enable = true;
          package = pkgs.unstable.pi-coding-agent;
          settings = {
            defaultProvider = "openrouter";
            defaultModel = "deepseek/deepseek-v4.1-flash-1214";
          };
        };

        # Portal inner tmux — behavioral settings only, no status/keybindings
        # (status is disabled by the portal launcher, josh's outer tmux handles chrome)
        programs.tmux = {
          enable = true;
          mouse = true;
          keyMode = "vi";
          escapeTime = 0;
          terminal = "tmux-256color";
          historyLimit = 20000;
          extraConfig = ''
            # Match josh's scroll speed
            bind -T copy-mode-vi WheelUpPane select-pane \; send-keys -X -N 2 scroll-up
            bind -T copy-mode-vi WheelDownPane select-pane \; send-keys -X -N 2 scroll-down

            # 24-bit color passthrough
            set -as terminal-features ",xterm-256color:RGB"
            set-option -g focus-events on

            # Send rich keypress info
            set -s extended-keys on
            set -g extended-keys-format csi-u
            set -as terminal-features ",xterm-256color:extkeys"
          '';
        };
        programs.gpg = {
          enable = true;
          # josh's key, so ada can encrypt to it (sops PGP recipient) and
          # verify his signatures. Ultimate trust makes it valid without a
          # certification from ada's own key; he is her operator.
          # ada's own key (secret half imported from sops below) needs the
          # same, or her signatures verify as [unknown].
          publicKeys = [
            { source = ./josh-gpg-public.asc; trust = "ultimate"; }
            { source = ./ada-gpg-public.asc; trust = "ultimate"; }
          ];
        };
        programs.git.signing.key = "6CD1AEABA566EC82";
        # ssh-agent for SSH (GPG agent handles signing only, not SSH)
        services.ssh-agent.enable = true;
        # Trusted SSH hosts are nix-defined and immutable: UserKnownHostsFile
        # points at a read-only store file, so ada cannot trust-on-first-use an
        # unknown or changed host key. New hosts are a reviewed config change,
        # not a runtime decision; StrictHostKeyChecking=yes fails closed.
        programs.ssh = {
          enable = true;
          # HM's implicit "*" defaults are going away; they matched OpenSSH's
          # own apart from UserKnownHostsFile (set here) and ControlPath
          # (unused with ControlMaster off).
          enableDefaultConfig = false;
          settings."*" = {
            UserKnownHostsFile = builtins.toString (pkgs.writeText "ada-known_hosts" ''
              github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
              silo.loom.farm ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK429xZppZkGFdlhM3GnINUJD2K1/aiweypMQUp4Sw+s
              mino.lan,10.0.2.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIRoK8+kwamz4VpHNEca1lH4Hf9jsg5+/NlJ4I1mtOEq
              6bit.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOyRuKkv7YgbRHUs9X5OFYxIbxklXYuOqUT4/bBP0Wm4
              kago.local,[kago.local]:9222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAf1cvzv6UreS8T4iDhfIHFxpCliPqy44laz+TpZS2lm
              # mantissa over the mesh only (sshd opens on mesh0). Verified: ssh-to-age of this key = mantissa_age in .sops.yaml (read on the machine)
              mantissa,mantissa.mesh.internal,10.101.0.5 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICnq6YwXADEQN/zN23J78gduOGGjmGTWdZaaAJq+tyOD
              # seed ATL1 nodes — verified: ssh-to-age of each matches its recipient in seed/infra/.sops.yaml
              seed-atl1-1,96.30.205.16 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOzJ+UhlD7jy1CClHQGJq1SL749py9PAkarrlC5iSUDl
              seed-atl1-2,144.202.24.202 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINP5XgWqIf/gHu321MPL/uPYskVany0K3tvazGjsJH4V
              seed-atl1-3,155.138.232.75 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIJMIm0e1MBAogdHi3/GfWtPW6R7NOwpTIE2HVx8yEla
              @cert-authority venus.lan,venus.local ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBHRWwpqbzOCH6pPGfEYh5d+cbFnUEIEw0xPfiTDS7QKek7YI5hqwN1L+cZkEntqsMukQiFyIDCc7nGNszPxiBlg=
            '');
            StrictHostKeyChecking = "yes";
            # Notice a dead connection within ~1 min (4 missed probes, 15 s
            # apart) instead of hanging on it: a long remote command then
            # exits 255 instead of waiting forever for output.
            ServerAliveInterval = 15;
            ServerAliveCountMax = 4;
          };
          settings."seed-atl1-1" = { HostName = "96.30.205.16"; User = "ada"; };
          settings."seed-atl1-2" = { HostName = "144.202.24.202"; User = "ada"; };
          settings."seed-atl1-3" = { HostName = "155.138.232.75"; User = "ada"; };
        };
        # command-not-found handler: suggest nix run instead of failing silently.
        # Also the BASH_ENV init file (see profileExtra), so it is sourced by
        # non-interactive `bash -c` too.
        home.file.".local/share/bash/command-not-found.sh".text = ''
          command_not_found_handle() {
            echo "$1: command not found — try: nix run nixpkgs#$1 -- ''${@:2}" >&2
            return 127
          }
        '';
        # Import keys and set env on login
        programs.bash.profileExtra = ''
          export BASH_ENV="$HOME/.local/share/bash/command-not-found.sh"
          export SSH_AUTH_SOCK="$XDG_RUNTIME_DIR/ssh-agent"
          if [ -f ${config.sops.secrets."ada/gpg-key".path} ]; then
            gpg --batch --import ${config.sops.secrets."ada/gpg-key".path} 2>/dev/null || true
          fi
          ssh-add -l &>/dev/null || ssh-add ~/.ssh/id_ed25519 2>/dev/null || true
          export GH_TOKEN="$(cat ${config.sops.secrets."ada/gh-pat".path} 2>/dev/null || true)"
          export VULTR_API_KEY="$(cat ${config.sops.secrets."ada/vultr-api-key".path} 2>/dev/null || true)"
        '';
        accounts.email.accounts.ada = {
          primary = true;
          address = "ada@6bit.com";
          realName = "Ada";
          imap = {
            host = "mail.6bit.com";
            port = 993;
          };
          smtp = {
            host = "mail.6bit.com";
            port = 587;
            tls.useStartTls = true;
          };
          userName = "ada@6bit.com";
          passwordCommand = "cat ${config.sops.secrets."ada/email-password".path}";
          msmtp.enable = true;
          neomutt = {
            enable = true;
            extraConfig = ''
              set sort = reverse-date
            '';
          };
        };
        programs.msmtp.enable = true;
        programs.neomutt.enable = true;
        programs.neovim = {
          enable = true;
          vimAlias = true;
          defaultEditor = true;
          withPython3 = false;
          withRuby = false;
        };
        programs.bash.shellAliases = {
          ll = "ls --color=auto";
        };
        # Periodic TTS narrator — summarizes work log every 3 minutes
        systemd.user.services.ada-narrator = {
          Unit.Description = "Ada TTS narrator — periodic work log summary";
          Service = {
            Type = "oneshot";
            ExecStart = lib.getExe pkgs.mynix.ada-narrator;
            Environment = [
              "PULSE_SERVER=tcp:127.0.0.1:4713"
            ];
          };
        };
        systemd.user.timers.ada-narrator = {
          Unit.Description = "Ada TTS narrator timer";
          Timer = {
            OnBootSec = "3min";
            OnUnitActiveSec = "3min";
          };
          Install.WantedBy = [ "timers.target" ];
        };
      };
    };

    # One `claude setup-token` sign-in for the machine's agents (subscription,
    # not API billing). ada keeps her own /login for now.
    claudeCode.oauthTokenSecret = "nuketown/claude-oauth-token";
    agents.ada.claudeCode.oauthTokenFile = null;

    # The approval reviewer: a plain-English, adversarial analysis on every
    # card. No sudo; each review is a fresh `claude -p` with no tools.
    agents.reviewer = {
      enable = true;
      uid = 1101;
      role = "reviewer";
      description = ''
        Reviews sudo requests on signi: reads the request and any snapshotted
        scripts and writes a plain-English, adversarial analysis for josh.
      '';
      git = { name = "Reviewer"; email = "reviewer@6bit.com"; };
      claudeCode.enable = true;
      extraHomeConfig.home.stateVersion = "25.11";
    };
    approval.reviewer.enable = true;
  };

  environment.systemPackages = with pkgs; [
    arduino
    audacity
    edgetx
    librewolf
    irssi
    kdePackages.kdenlive
    unstable.lmstudio
    unstable.obsidian
    prismlauncher
    pcsclite
    powertop
    saleae-logic-2
    spice
    #(mynix.NvidiaOffloadApp steam "steam")
    xclip
    xr-hardware
    yubikey-personalization
    
    mynix.cc-prism
    mynix.cura
    mynix.blhelisuite32
    mynix.rotorflight-blackbox
    mynix.rotorflight-configurator
    mynix.inav-configurator
    #(mynix.NvidiaOffloadApp mynix.HELI-X "HELI-X")
    mynix.HELI-X
    mynix.HELI-X11

    # CUDA build; kernel targets come from nixpkgs.config.cudaCapabilities below
    (llama-cpp.override { cudaSupport = true; })
  ];

  ###
  # Which unfree packages to allow
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (pkgs.lib.getName pkg) [
    "nvidia-x11"
    "nvidia-settings"
    "discord"
    "discord-unwrapped"
    "HELI-X"
    "joypixels"
    "libfprint-2-tod1-goodix-550a"
    "lmstudio"
    "resilio-sync"
    "saleae-logic-2"
    "steam"
    "steam-unwrapped"
    "obsidian"
    "claude-code"
    # CUDA redistributables for llama-cpp (NVIDIA binaries, hash-pinned)
    "cccl"
    "cuda_crt"
    "cuda_cudart"
    "cuda_nvcc"
    "cuda_nvrtc"
    "libcublas"
    "libnvvm"
  ];
  nixpkgs.config.joypixels.acceptLicense = true;
  # Only compile CUDA kernels for the RTX 4000 Ada (sm_89): much shorter
  # builds, but store paths no CUDA cache has, so they always build locally.
  nixpkgs.config.cudaCapabilities = [ "8.9" ];

  # Derive ada's age key from SSH private key for sops decryption.
  # Runs after sops-nix decrypts the SSH key.
  systemd.services.ada-age-key = {
    description = "Derive ada's age key from SSH key";
    after = [ "sops-install-secrets.service" ];
    wants = [ "sops-install-secrets.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "ada-age-key" ''
        if [ -f /agents/ada/.ssh/id_ed25519 ]; then
          mkdir -p /agents/ada/.config/sops/age
          ${pkgs.ssh-to-age}/bin/ssh-to-age -private-key \
            -i /agents/ada/.ssh/id_ed25519 \
            -o /agents/ada/.config/sops/age/keys.txt
          chown ada:ada /agents/ada/.config/sops/age/keys.txt
          chmod 600 /agents/ada/.config/sops/age/keys.txt
        fi
      '';
    };
  };

  # Seed: k3s + nix-snapshotter + Kata/CLH (VM-isolated pods)
  seed = {
    enable = false;
    k3s.port = 6444;
    persistence.enable = true;
    persistence.path = "/persist";
  };

  # ── Backup: external 4TB btrfs+LUKS drive ────────────────────
  # Auto-unlocks when plugged in using sops-decrypted key, then btrbk
  # snapshots @home and @persist to the backup drive.
  #
  # LUKS key is base64-encoded in sops — decode before use.
  systemd.services."unlock-backup" = {
    description = "Unlock external backup drive";
    requires = [ "dev-disk-by\\x2duuid-e7977738\\x2d6ffa\\x2d4b62\\x2d850c\\x2de8f744e6cb30.device" ];
    after = [
      "dev-disk-by\\x2duuid-e7977738\\x2d6ffa\\x2d4b62\\x2d850c\\x2de8f744e6cb30.device"
      "sops-install-secrets.service"
    ];
    wants = [ "sops-install-secrets.service" ];
    wantedBy = [ "dev-disk-by\\x2duuid-e7977738\\x2d6ffa\\x2d4b62\\x2d850c\\x2de8f744e6cb30.device" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "unlock-backup" ''
        if [ -e /dev/mapper/backup ]; then
          echo "backup already unlocked"
          exit 0
        fi
        ${pkgs.coreutils}/bin/base64 -d ${config.sops.secrets."backup/luks-key".path} | \
          ${pkgs.cryptsetup}/bin/cryptsetup open \
            /dev/disk/by-uuid/e7977738-6ffa-4b62-850c-e8f744e6cb30 \
            backup --key-file=- --allow-discards
      '';
      ExecStop = "${pkgs.cryptsetup}/bin/cryptsetup close backup";
    };
  };

  systemd.mounts = [{
    where = "/mnt/backup";
    what = "/dev/mapper/backup";
    type = "btrfs";
    options = "compress=zstd:3,noatime,nofail";
    bindsTo = [ "unlock-backup.service" ];
    after = [ "unlock-backup.service" ];
    wantedBy = [ "unlock-backup.service" ];
  }];

  services.btrbk.instances.backup = {
    onCalendar = "daily";
    settings = {
      snapshot_preserve_min = "2d";
      snapshot_preserve = "7d 4w 3m";
      target_preserve_min = "2d";
      target_preserve = "7d 4w 6m 1y";
      snapshot_dir = "_snapshots";
      volume."/home" = {
        target = "/mnt/backup/home";
        subvolume = ".";
      };
      volume."/persist" = {
        target = "/mnt/backup/persist";
        subvolume = ".";
      };
    };
  };

  system.stateVersion = "24.11";

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  # /boot is a 487M ESP and each generation carries a kernel + initrd plus an
  # nvidia-primary specialisation entry (~100M/gen). 10 overfills it and a
  # kernel bump then fails bootloader install ("No space left on device"), so
  # cap generations low enough that the ESP can't fill during a switch.
  # The limit counts generations, but the worst case is every one carrying a
  # different kernel: 5 x ~118M overfills the ESP; 3 (~354M) plus the fwupd
  # capsule fits. The builder prunes before copying, so the switch only needs
  # room for the new generation.
  boot.loader.systemd-boot.configurationLimit = 3;

  # The stock microcode-intel blob carries every Intel CPU (~16M), and each
  # initrd (two per generation) prepends it. Keep only this CPU's entry: Core
  # Ultra 9 185H, CPUID signature 0xa06a4 (family 6, model 0xaa, stepping 4).
  # A new CPU here (board swap) needs this signature updated, or the early
  # update silently does nothing. The check below catches a filter that
  # matched nothing or never applied.
  hardware.cpu.intel.microcodePackage = pkgs.microcode-intel.overrideAttrs (old: {
    installPhase = builtins.replaceStrings
      [ "-w kernel/x86/microcode/GenuineIntel.bin" ]
      [ "-s 0xa06a4 -w kernel/x86/microcode/GenuineIntel.bin" ]
      old.installPhase;
    postInstall = (old.postInstall or "") + ''
      size=$(stat -c %s kernel/x86/microcode/GenuineIntel.bin)
      if (( size == 0 || size > 2 * 1024 * 1024 )); then
        echo "microcode-intel: filtered blob is $size bytes; signature filter broken" >&2
        exit 1
      fi
    '';
  });
  boot.loader.efi.canTouchEfiVariables = true;
  # systemd initrd (needed by nuketown's subvol rollback service) is the only
  # initrd since 26.11; the boot.initrd.systemd.enable option was removed.

  # Load the iGPU driver in initrd (early KMS) so the LUKS/FDE prompt — and the
  # subsequent sops-YubiKey PIN — render on the external USB-C DP-alt monitor when
  # booting clamshell (lid closed). With only the efi simple-framebuffer, i915 loads
  # too late and the external DP-alt link never trains before login, so the whole
  # pre-X flow lands on the internal panel (must open the lid). Precedent: Framework
  # 13 Intel Ultra, same symptom, fixed by i915-in-initrd. iGPU only — never nvidia.
  boot.initrd.kernelModules = [ "i915" ];

  #boot.blacklistedKernelModules = [ "nouveau" "nvidia" ];

  security.polkit.enable = true;
  security.soteria.enable = true; # polkit auth agent

  # Trust the Switchy LAN Root CA (YubiKey-PIV-backed) system-wide so LAN
  # services issued by lan-cert (e.g. venus.lan) validate without skip-verify.
  # Public cert only; the CA private key never leaves the YubiKey PIV applet.
  security.pki.certificateFiles = [ ./lan-ca.crt ];

  security.tpm2.enable = true;
  security.tpm2.pkcs11.enable = true;  # expose /run/current-system/sw/lib/libtpm2_pkcs11.so
  security.tpm2.tctiEnvironment.enable = true;  # TPM2TOOLS_TCTI and TPM2_PKCS11_TCTI env variables

  networking.hostName = "signi"; # Define your hostname.
  networking.networkmanager.enable = true;
  networking.networkmanager.dns = "systemd-resolved";
#  networking.networkmanager.wifi.powersave = true;
  networking.networkmanager.wifi.scanRandMacAddress = true;
  networking.networkmanager.wifi.macAddress = "random";

  # Phone "mars" Bluetooth PAN tether, declared so its route priority is
  # reproducible. route-metric 50 beats wifi's default 600, so when mars is
  # connected it becomes the default route (matching the USB-tether behaviour),
  # while the wifi link to mino stays up for LAN. autoconnect=false: only used
  # deliberately (troubleshooting, or no-Starlink spots) — connecting it is the
  # explicit act, like plugging in USB, and it never grabs cellular just because
  # the phone is in BT range. (Static metrics can't do reachability-based
  # failover; scripts/wan-failover.sh remains for the "mino's WAN is dead but
  # wifi link is up" case.) UUID reused from the existing runtime profile.
  networking.networkmanager.ensureProfiles.profiles."mars Network" = {
    connection = {
      id = "mars Network";
      uuid = "b491a02d-175d-45b2-adc7-ef57e404a74e";
      type = "bluetooth";
      autoconnect = false;
      autoconnect-priority = 0;
    };
    bluetooth = {
      bdaddr = "04:00:6E:B4:95:71";
      type = "panu";
    };
    ipv4 = {
      method = "auto";
      route-metric = 50;
    };
    ipv6 = {
      method = "auto";
      addr-gen-mode = "default";
      route-metric = 50;
    };
  };
  # Open ports in the firewall.
  networking.firewall.allowedTCPPorts = [
    5000 # nix-serve binary cache (kago/mino substitute from signi.lan)
  ];
  networking.firewall.allowedUDPPorts = [
    # For networkmanager internet connection sharing dhcp dns
    53 67
    3333
    5353 # mDNS (systemd-resolved)
  ];
  networking.firewall.enable = true;

  # Set your time zone.
  time.timeZone = "America/Denver";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";

  # Decrypt sops age key via YubiKey GPG at boot (touch prompt on tty1)
  environment.etc."sops-age-key.gpg".source = ./age-key.txt.gpg;
  security.sops-age-yubikey = {
    enable = true;
    encryptedKeyFile = "/etc/sops-age-key.gpg";
    gpgPublicKey = ./josh-gpg-public.asc;
  };


  # WireGuard mesh (modules/networking/wg-mesh.nix). / is tmpfs, so the
  # key lives on /persist.
  mynix.wgMesh = {
    enable = true;
    stateDir = "/persist/var/lib/wireguard";
  };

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

  # Don't build in /tmp ramdisk
  systemd.services.nix-daemon = {
    environment = {
      # Location for temporary files
      TMPDIR = "/var/cache/nix";
    };
    serviceConfig = {
      # Create /var/cache/nix automatically on Nix Daemon start
      CacheDirectory = "nix";
      # Backstop: a runaway build or VM test is throttled, then killed, before
      # it can push the desktop into the kernel OOM killer.
      MemoryHigh = "28G";
      MemoryMax = "36G";
      # Builds yield the CPU to the desktop when it's contended (default 100).
      CPUWeight = 50;
    };
  };

  # The defaults (max-jobs = auto, cores = 0) let one build run 22 derivations
  # at once, each told to use all 22 cores; several agent builds at once then
  # saturate the machine. 4 jobs x 6 cores roughly fills it, no more.
  nix.settings = {
    max-jobs = 4;
    cores = 6;
  };

  # Binary cache for the other machines (served on the LAN, no WireGuard
  # needed). Signing key is in sops; clients pin the matching public key.
  services.nix-serve = {
    enable = true;
    port = 5000;
    secretKeyFile = config.sops.secrets."store-cache-key".path;
  };
  systemd.services.nix-serve = {
    after = [ "sops-install-secrets.service" ];
    wants = [ "sops-install-secrets.service" ];
  };

  # Backstop for the agents (all of ada's processes: claude-code sessions,
  # subagents, their nix evaluations). Over MemoryMax the OOM killer picks
  # inside ada's slice, not josh's session.
  systemd.slices."user-${toString config.nuketown.agents.ada.uid}" = {
    overrideStrategy = "asDropin";
    sliceConfig = {
      MemoryHigh = "32G";
      MemoryMax = "40G";
      CPUWeight = 50;
    };
  };
  
  # Even root should use the daemon for builds to avoid /tmp cache
  environment.variables.NIX_REMOTE = "daemon";

  # Default umask 027: new files not world-readable for any user
  security.loginDefs.settings.UMASK = "027";

  users.users.josh = {
    uid = 1000;
    group = "josh";
    homeMode = "750";
    initialHashedPassword = "$6$rounds=3000000$plps8mAYoxl.ngM7$UICj9iFn3SvWEBmD6Zsv0pWu8fru2jGNqvXazc7BjM9CJJxCna.du8yytejQeAL9yjQ.943AXyv8fjgSxOX.4.";
    isNormalUser = true;
    extraGroups = [
      "wheel"     # Enable ‘sudo’ for the user.
      "plugdev"   # Access to usb devices
      "dialout"   # Access to serials ports
      "wireshark" # Access to packet capture
      "libvirtd"  # virtmanager
      "video"     # backlight et al
      "tss"       # TPM
    ];

    # Large subuid/subgid ranges (were needed for k3s rootless, keeping for podman)
    subUidRanges = [
      { startUid = 100000; count = 4294304; }
    ];
    subGidRanges = [
      { startGid = 100000; count = 4294304; }
    ];
  };

  users.groups.josh = {
   gid = 1000;
  };

  # ALSA sequencer access for ada (Komplete Kontrol A61 control-surface work).
  # /dev/snd/seq is a global node (root:audio 0660), so the nuketown per-device
  # udev ACL cannot reach it; and the rawmidi node is held by PipeWire, so the
  # sequencer is the only usable MIDI path. Group membership is the only lever.
  users.users.ada.extraGroups = [ "audio" ];

  programs.steam.enable = true;
  hardware.steam-hardware.enable = true;

  programs.gnupg.agent = {
    enable = true;
    # SSH support handled per-user in home-manager (josh: gpg-agent, ada: ssh-agent)
  };

  hardware.acpilight.enable = true;

  services.actkbd = {
    enable = true;
    bindings = [
      { keys = [ 224 ]; events = [ "key" ]; command = "${lib.getExe pkgs.acpilight} -dec 10"; }
      { keys = [ 225 ]; events = [ "key" ]; command = "${lib.getExe pkgs.acpilight} -inc 10"; }
    ];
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
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
    # No jack.enable: it puts PipeWire's libjack on everyone's LD_LIBRARY_PATH
    # (deprecated in 26.11). JACK clients get it per program instead, via
    # pw-jack or a wrapper (see ardour in users/josh/machines/signi).
    # Allow ada (and other local users) to play audio via PulseAudio TCP
    extraConfig.pipewire-pulse."30-tcp" = {
      "pulse.cmd" = [{
        cmd = "load-module";
        args = "module-native-protocol-tcp listen=127.0.0.1 auth-anonymous=1";
      }];
    };
  };

  # Power/Thermal management
  services.thermald.enable = true;

  # Fingerprint auth
  services.fprintd = {
    enable = true;
    tod = {
      enable = true;
      driver = pkgs.libfprint-2-tod1-goodix-550a;
    };
  };
  systemd.services.fprintd = {
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "simple";
  };
  security.pam.lidCheck = {
      enable = true;
      services.swaylock.enable = false;
  };

  services.udev.packages = [
    # pkgs.mynix.stm-dfu-udev-rules  # Disabled: conflicts with ada setfacl rules below
    pkgs.qmk-udev-rules
    # Sony cameras (all modes, incl. the firmware updater's 054c:03e2): seat
    # user access, so a qemu:///session VM can pass them through by vendor ID.
    # Its own file: uaccess must be tagged before 73-seat-late.rules applies
    # ACLs, and extraRules lands in 99-local.rules.
    (pkgs.writeTextDir "lib/udev/rules.d/70-sony-camera.rules" ''
      SUBSYSTEM=="usb", ATTR{idVendor}=="054c", TAG+="uaccess"
    '')
  ];

  services.udev.extraRules = ''
    # LimeSuite
    SUBSYSTEM=="usb", ATTR{idVendor}=="04b4", ATTR{idProduct}=="8613", SYMLINK+="stream-%k", MODE="666"
    SUBSYSTEM=="usb", ATTR{idVendor}=="04b4", ATTR{idProduct}=="00f1", SYMLINK+="stream-%k", MODE="666"
    SUBSYSTEM=="usb", ATTR{idVendor}=="0403", ATTR{idProduct}=="601f", SYMLINK+="stream-%k", MODE="666"
    SUBSYSTEM=="usb", ATTR{idVendor}=="1d50", ATTR{idProduct}=="6108", SYMLINK+="stream-%k", MODE="666"
    SUBSYSTEM=="xillybus", MODE="666"
    SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6001", MODE="0666"

    # Dell U4025QW Monitor Firmware Update Utility (M3T105 .deb)
    # Source: 99-monitorfirmwareupdateutility-U4025QW.rules
    # USB Hub HID — firmware update interfaces on the monitor's MCU/scaler
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="1101", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="1100", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="2530", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="2740", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="2840", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="4940", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="7040", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="7240", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="7260", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="274e", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="274f", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="274c", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="284b", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="284c", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="284e", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="724a", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="724b", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="724c", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="724e", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="724f", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0451", ATTRS{idProduct}=="3410", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0451", ATTRS{idProduct}=="82ff", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="187c", ATTRS{idProduct}=="1015", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="187c", ATTRS{idProduct}=="100d", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="1b20", ATTRS{idProduct}=="0300", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="1da0", ATTRS{idProduct}=="551e", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="1da0", ATTRS{idProduct}=="551f", MODE:="0666"
    # USB Hub
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="5409", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0bda", ATTRS{idProduct}=="5483", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="2109", ATTRS{idProduct}=="a822", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="4206", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="4216", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="7206", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="7216", MODE:="0666"
    # USB Camera (Dell C-series webcam attachment)
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c00a", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c00c", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c024", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c03d", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d003", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d004", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d005", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d006", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d007", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d008", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d009", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d00a", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="d00b", MODE:="0666"
    # USB Audio (Dell webcam attachment)
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c00b", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c00d", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c00f", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c032", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c034", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c036", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c03b", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c01b", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c01c", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c068", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c06a", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c06b", MODE:="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="413c", ATTRS{idProduct}=="c06c", MODE:="0666"
    # USB Ethernet (built into U4025QW)
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="1de1", ATTRS{idProduct}=="f2f0", MODE:="0666"
    # USB Touch
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="25b5", ATTRS{idProduct}=="0165", MODE:="0666"

  '';

  hardware.bluetooth.enable = true;
  services.blueman.enable = true;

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

  #environment.sessionVariables = {
  #  LIBVA_DRIVER_NAME = "iHD";
  #};
  ## Modeset driver plz
  hardware.nvidia = {
    modesetting.enable = true;
    powerManagement.finegrained = true;
    open = true;
    nvidiaSettings = true;
    prime = {
      offload = {
        enable = true;
        enableOffloadCmd = true;
      };
      
      nvidiaBusId = "PCI:1:0:0";
      intelBusId = "PCI:0:2:0";
    };
    # To update: get the latest production version from
    # https://www.nvidia.com/en-us/drivers/unix/, set `version` below,
    # blank out openSha256/settingsSha256/sha256_64bit, then run
    # `nixos-rebuild build` repeatedly — each build prints one hash
    # mismatch; paste the `got:` value into the matching field and
    # rebuild until it succeeds. Build order varies, so match by the
    # FAILED DEPENDENT derivation named in the error, not the source.drv
    # name (both settings and open unpack a store path called "source"):
    #   NVIDIA-Linux-x86_64-*.run       → sha256_64bit
    #   source.drv feeding nvidia-settings → settingsSha256  (GTK app source)
    #   source.drv feeding nvidia-open     → openSha256       (kernel modules)
    # A reboot is required to load the new kernel module.
    package = config.boot.kernelPackages.nvidiaPackages.mkDriver {
      version = "620.85.02";
      openSha256 = "sha256-pMAfJikevW482raBJdRBfqMwP9tJemA2znTVJRumPCo=";
      settingsSha256 = "sha256-FNI2CPrH4Bwde4lHH4jiR8veuZLkz9mzJqnYfRRkMws=";
      sha256_64bit = "sha256-fk2KHmkMo9S5vVZQ0ZRQuGTvlw600Kizp038uEOV5TQ=";
      sha256_aarch64 = "";
      persistencedSha256 = "";
    };
  };

  ###
  # Automatic display switching. Profiles match by EDID (matchEdid); the
  # port names below are canonical placeholders that autorandr renames
  # at apply time to whatever port the EDID is actually on (e.g. DP-1 →
  # DP-2 on base iGPU boot, DP-1 → DP-1-1 on the nvidia-primary spec).
  services.autorandr = let
    edid-laptop = "00ffffffffffff0030e488070000000000210104a5221678030f95ae5243b0260f505400000001010101010101010101010101010101353c80a070b023403020360059d71000001a2a3080a070b023403020360059d71000001a000000fe004d34573535803136305755340a0000000000024131b2001000000a410a20200088";
    edid-dell = "00ffffffffffff0010ac08434c37393202240104b55d27783bd9a5b04f3db1240e5054a54b00714f81008180a940b300d1c0d100e1c0d44600a0a0381f4030203a00a1883100001a000000ff0042374c4d3838340a2020202020000000fc0044454c4c20553430323551570a000000fd0c3078191996010a202020202020024502031ff152c17e7b6661605f5e5d101f04131211030201230907078301000050d000a0f0703e8030203500a1883100001a565e00a0a0a0295030203500a1883100001a00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000094701279030001000c4d24500f001470081078899903013cf8120186ff139f002f801f006f083d000200090013440206ff137b01a38057006f0859000780090091870006ff139f002f801f006f081e0002000900000000000000000000000000000000000000000000000000000000000000000000000000000000000000004c90";
  in {
    enable = true;
    matchEdid = true;
    defaultTarget = "laptop";

    profiles = {
      laptop = {
        fingerprint.eDP-1 = edid-laptop;
        config.eDP-1 = {
          enable = true;
          primary = true;
          mode = "1920x1200";
          position = "0x0";
          rate = "60.00";
        };
      };
      docked = {
        fingerprint.DP-1 = edid-dell;
        config.DP-1 = {
          enable = true;
          primary = true;
          mode = "5120x2160";
          position = "0x0";
          rate = "60.00";
        };
      };
      docked-open = {
        fingerprint.eDP-1 = edid-laptop;
        fingerprint.DP-1 = edid-dell;
        config.eDP-1.enable = false;
        config.DP-1 = {
          enable = true;
          primary = true;
          mode = "5120x2160";
          position = "0x0";
          rate = "60.00";
        };
      };
      dual = {
        fingerprint.eDP-1 = edid-laptop;
        fingerprint.DP-1 = edid-dell;
        config.DP-1 = {
          enable = true;
          primary = true;
          mode = "5120x2160";
          position = "0x0";
          rate = "60.00";
        };
        config.eDP-1 = {
          enable = true;
          mode = "1920x1200";
          position = "5120x480";
          rate = "60.00";
        };
      };
    };

    # Switch profile on lid open/close (not just display hotplug)
    hooks.postswitch = {
      "notify" = "echo 'autorandr: switched to $AUTORANDR_CURRENT_PROFILE'";
      "lid-closed-edp-off" = "${lid-closed-edp-off}";
    };
  };

  # Lid listener: josh's autorandr-lid user service (users/josh/machines/
  # signi), driven by logind's LidClosed D-Bus signal.

  # acpid has no handlers here; the nvidia module enables it because the
  # nvidia X driver reads events from its socket (AC/battery, dock; those
  # arrive over netlink). In --netlink mode acpid also opens every input
  # device with a key in its table, keyboards included. Nothing here uses
  # those events, so deny all of /dev/input: the opens fail with EPERM and
  # acpid skips them.
  systemd.services.acpid.serviceConfig.DevicePolicy = "closed";

  # Don't suspend on a closed lid while on AC. signi runs lid-closed and
  # docked; logind only ignores the lid while it sees an external display,
  # so when X went away mid-switch (2026-11-30) it suspended, s2idle never
  # finished, and the machine needed a hard reset. Battery still suspends.
  services.logind.settings.Login.HandleLidSwitchExternalPower = "ignore";

  ###
  # X11 windowing system.
  services.xserver = {
    enable = true;

    videoDrivers = [ "nvidia" ];

    dpi = 96;

    desktopManager = {
      runXdgAutostartIfNone = true;
      xterm.enable = false;
    };

    displayManager = {
      # mkAfter: on the nvidia-primary spec the PRIME module appends
      # `xrandr --setprovideroutputsource …; xrandr --auto`. Run before
      # that, autorandr can't see the NVIDIA outputs yet, and --auto
      # re-lights the closed-lid eDP afterwards.
      setupCommands = lib.mkAfter ''
        ${pkgs.autorandr}/bin/autorandr --change --match-edid --default laptop
        ${lid-closed-edp-off}
      '';
    };

    xkb = {
      # map caps to escape.
      options = "caps:escape";
    };

    windowManager.i3 = {
      enable = true;
      package = pkgs.i3;
      extraPackages = [ ];
    };
  };

  services.displayManager = {
    defaultSession = "none+i3";
  };

  xdg.portal = {
    enable = true;
    config = {
      common = {
        default = [ "lxqt" ];
      };
    };
    extraPortals = with pkgs; [
      lxqt.xdg-desktop-portal-lxqt
    ];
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

  specialisation = {
    nvidia-primary.configuration = {
      # NVIDIA's ICD manifest is nvidia_icd.json (it was nvidia_icd.x86_64.json
      # in the 580 era). Pointing at a missing file leaves the Vulkan loader
      # with zero drivers, which is what broke SteamVR's compositor ("Failed to
      # initialize SDL vulkan"). Check `ls /run/opengl-driver/share/vulkan/icd.d`
      # after driver bumps.
      environment.sessionVariables = {
        VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/nvidia_icd.json";
        VK_ICD_FILENAMES = "/run/opengl-driver/share/vulkan/icd.d/nvidia_icd.json";
        NODEVICE_SELECT = "1"; 
      };

      hardware.nvidia = {
        powerManagement.finegrained = lib.mkForce false;
        powerManagement.enable = true;
        # 620.85.02 doesn't advertise PRIME "Source Output" on the NVIDIA X
        # screen (xrandr --listproviders: NVIDIA-0 cap 0x0), so
        # --setprovideroutputsource fails with BadValue and the Intel-wired
        # eDP stays black. Keep this spec on 595 until a newer driver fixes it.
        package = lib.mkForce (config.boot.kernelPackages.nvidiaPackages.mkDriver {
          version = "595.112.07";
          openSha256 = "sha256-nQnXGCcvo4i7eGaVft3Xc9dRUPPH0v9Zi87cfI4i/Ys=";
          settingsSha256 = "sha256-2bWSou/9J3EojhSRXBol/+yGGu2XZ6EuCptb5qXHM14=";
          sha256_64bit = "sha256-Gjjs1Tii2mIypzMBhAY69Z6fyUbJCMylVb0HkJhIufA=";
          sha256_aarch64 = "";
          persistencedSha256 = "";
        });
        prime = {
          sync.enable = true;
          offload = {
            enable = lib.mkForce false;
            enableOffloadCmd = lib.mkForce false;
          };
        };
      };
    };
  };

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;

  ###
  # SERVICES
  virtualisation = {
    containers.enable = true;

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
  # Thunar services
  services.gvfs.enable = true;
  services.tumbler.enable = true; 

  services.printing = {
    enable = true;
  };

  # iDevice comms
  #services.usbmuxd.enable = true;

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

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;

  # systemd-resolved handles unicast DNS; mDNS is avahi's (one stack on
  # 5353, same as kago/mino/mantissa). The wg-mesh module advertises and
  # browses _wgmesh._udp through avahi. resolved did mDNS from 2026-02-16
  # (a2281c1) after .local resolution trouble; if that comes back, the
  # alternative is a resolved backend for wg-mesh (dnssd + BrowseServices).
  services.resolved = {
    enable = true;
    #dnssec = "allow-downgrade";
    settings.Resolve.MulticastDNS = "no";
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;  # .local lookups through avahi
  };

  services.fwupd.enable = true;

  services.kubo = {
    enable = false;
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
