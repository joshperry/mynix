{
  description = "NixOS configurations";

  inputs = {
    nixpkgs = { url = "github:nixos/nixpkgs/nixos-26.05"; };
    nixpkgs-unstable = { url = "github:nixos/nixpkgs/nixos-unstable"; };
    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko/latest";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    impermanence = { url = "github:nix-community/impermanence"; };
    flake-parts.url = "github:hercules-ci/flake-parts";
    nuketown = {
      url = "github:joshperry/nuketown";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
      inputs.impermanence.follows = "impermanence";
    };
    couchmail = {
      url = "github:joshperry/couchmail";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Prosody modules: patched mod_unified_push + pubsub→UnifiedPush bridge
    pubsub-push = {
      url = "github:nuketownada/pubsub-push";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    seed = {
      url = "git+ssh://silo.loom.farm/seed.git";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.sops-nix.follows = "sops-nix";
    };
    # PCP (Performance Co-Pilot) for Cockpit metrics history — a full nixpkgs
    # tree pinned to the open PR #495646 (adds the pcp package + services.pcp
    # module). Pinned to the PR head commit, not the branch, for reproducibility.
    # Drop this input and switch to pkgs.pcp once the PR merges upstream.
    nixpkgs-pcp.url = "github:randomizedcoder/nixpkgs/c6b29bed121ea607a0a0e90277720666c05c8726";
  };

  outputs = inputs@{ self, nixpkgs, nixpkgs-unstable, home-manager, nuketown, couchmail, sops-nix, flake-parts, ... }:
  let
    # Temporary input pins, printed as a warning on every host build.
    # Remove the entry when the input is reverted.
    tempPins = [
    ];

    packages = { ... }: {
      nixpkgs.overlays = [
        # Want python310
        #(final: prev: {
        #  python3 = final.python310;
        #  python3Packages = final.python310.pkgs;
        #})

        # Private package overlay set
        (final: prev:
          import ./packages { pkgs = prev; }
        )

        # Guerrilla-backport the aioimaplib test fix. nixpkgs 1762f3a
        # (iroco-co/aioimaplib#138, "fix tests") landed on unstable but not
        # release-26.05, so 26.05's aioimaplib fails its test suite under the
        # current Python and breaks nuketown-daemon. Graft unstable's package
        # EXPRESSION (same 2.0.1 source, just carrying the compat patch) into
        # our 26.05 python sets — nothing in it is 3.14-specific but the patch
        # filename. Drop this once 26.05 carries the fix.
        # Unstable's 2.0.3 test_idle times out intermittently (failed two
        # signi builds on 2026-11-30, passed on rebuild), so skip it.
        (final: prev: {
          pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
            (pyfinal: pyprev: {
              aioimaplib = (pyfinal.callPackage
                "${inputs.nixpkgs-unstable}/pkgs/development/python-modules/aioimaplib"
                { }).overridePythonAttrs (old: {
                  disabledTests = (old.disabledTests or [ ]) ++ [ "test_idle" ];
                });
            })
          ];
        })

        # Seed flake packages
        (final: prev: {
          mynix = (prev.mynix or {}) // {
            silo = prev.writeShellApplication {
              name = "silo";
              runtimeInputs = with final; [ git jq coreutils ];
              text = builtins.readFile "${inputs.seed}/instances/silo/cli/silo";
            };
          };
        })
      ]; 
    };

    registry = _: {
      nix.registry = { #def.registry
        nixpkgs.flake = inputs.nixpkgs;
        nixpkgs-unstable.flake = inputs.nixpkgs-unstable;
      };
    };
      
    nixosSystem = { name, system, users, sysmodules ? [] }: #def.nixosSystem
    let
      targetSystem = nixpkgs.lib.nixosSystem {
        modules = [
          { nixpkgs.hostPlatform = system; }
          packages
          registry
          ./modules
          sops-nix.nixosModules.sops
          ./machines/${name}/configuration.nix #def.machineConfig
          ({config, ...}: {
            nixpkgs.overlays = [
              (final: prev: {
                unstable = import nixpkgs-unstable { #def.unstable
                  inherit system;
                  config.allowUnfreePredicate = config.nixpkgs.config.allowUnfreePredicate or (_: false);
                };
              })
            ];
          })
          { warnings = map (p: "TEMP PIN: ${p}") tempPins; }
          # the commit each build came from ("<rev>-dirty" for a dirty tree);
          # nuketown's switch card compares it with the repo's HEAD
          { system.configurationRevision = self.rev or self.dirtyRev or null; }
          home-manager.nixosModules.home-manager
          {
            home-manager.users = users;  #ref.hmUsers

            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
          }
        ] ++ sysmodules;
      };

      installer =
        let
          pkgs = nixpkgs.legacyPackages.${system};
          lib = pkgs.lib;
          flakeOutPaths =
            let
              collector =
                parent:
                map (
                  child:
                  [ child.outPath ] ++ (if child ? inputs && child.inputs != { } then (collector child) else [ ])
                ) (lib.attrValues parent.inputs);
            in
            lib.unique (lib.flatten (collector self));
          dependencies = [
            targetSystem.pkgs.stdenv.drvPath
            (targetSystem.pkgs.closureInfo { rootPaths = [ ]; }).drvPath

            # https://github.com/NixOS/nixpkgs/blob/f2fd33a198a58c4f3d53213f01432e4d88474956/nixos/modules/system/activation/top-level.nix#L342
            targetSystem.pkgs.perlPackages.ConfigIniFiles
            targetSystem.pkgs.perlPackages.FileSlurp

            targetSystem.config.system.build.toplevel
            targetSystem.config.system.build.diskoScript
            targetSystem.config.system.build.diskoScript.drvPath
          ] ++ flakeOutPaths;
          closureInfo = pkgs.closureInfo { rootPaths = dependencies; };

          installerSystem = nixpkgs.lib.nixosSystem {
            modules = [
              { nixpkgs.hostPlatform = system; }
              "${nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"
              registry
              ({ pkgs, lib, config, ... }: {

                environment.etc."install-closure".source = "${closureInfo}/store-paths";

                nix = {
                  settings.experimental-features = ["nix-command" "flakes"];
                  extraOptions = "experimental-features = nix-command flakes";
                };

                services = {
                  openssh.settings.PermitRootLogin = lib.mkForce "yes";
                };

                boot = {
                  kernelPackages = pkgs.linuxPackages_latest;
                  supportedFilesystems = lib.mkForce ["btrfs" "reiserfs" "vfat" "f2fs" "xfs" "ntfs" "cifs"];
                };

                networking = {
                  hostName = name;
                };

                # gnome power settings do not turn off screen
                systemd = {
                  services.sshd.wantedBy = pkgs.lib.mkForce ["multi-user.target"];
                  targets = {
                    sleep.enable = false;
                    suspend.enable = false;
                    hibernate.enable = false;
                    hybrid-sleep.enable = false;
                  };
                };

                environment.systemPackages = with pkgs; [
                  (writeShellScriptBin "install-system" ''
                    set -e
                    
                    TARGET="${targetSystem.config.system.build.toplevel}"
                    HOSTNAME="${name}"
                    
                    echo "=== Installing NixOS: $HOSTNAME ==="
                    echo "Target closure: $TARGET"
                    echo ""
                    
                    exec ${pkgs.disko}/bin/disko-install --flake "${self}#${name}"

                    #echo "Partitioning disk..."
                    #${lib.getExe pkgs.disko} --flake ${self}#${name}
                    #
                    #echo "Installing system..."
                    #nixos-install --system "$TARGET" --no-root-passwd
                    
                    echo ""
                    echo "Done! You can reboot now."
                  '')
                ];

                environment.shellInit = ''
                  echo ""
                  echo "=== NixOS Installer for ${name} ==="
                  echo "Run: install-system"
                  echo ""
                '';

              })
            ];
          };

          isoImage = installerSystem.config.system.build.isoImage;
          isoScript = pkgs.writeShellScriptBin "write-iso" ''
            set -e
            
            ISO=$(ls "${isoImage}/iso/"*.iso)

            if [[ -z "$1" ]]; then
              echo "Usage: write-iso /dev/sdX"
              echo ""
              echo "Available block devices:"
              lsblk -d -o NAME,SIZE,MODEL | grep -v loop
              exit 1
            fi
            
            DEVICE="$1"
            
            if [[ ! -b "$DEVICE" ]]; then
              echo "Error: $DEVICE is not a block device"
              exit 1
            fi
            
            if mount | grep -q "$DEVICE"; then
              echo "Error: $DEVICE appears to be mounted"
              exit 1
            fi
            
            echo "Writing: $ISO"
            echo "To:      $DEVICE"
            echo ""
            read -p "This will ERASE $DEVICE. Continue? [y/N] " confirm
            [[ "$confirm" != [yY] ]] && exit 1
            
            ${pkgs.lib.getExe pkgs.pv} "$ISO" | sudo dd of="$DEVICE" bs=4M oflag=direct 2>/dev/null
            echo ""
            echo "Done! You can remove the device."
          '';
        in
        installerSystem // { inherit isoScript; };
    in
    targetSystem // { inherit installer; };

    # Where deploysys reaches each remotely deployed host
    deployAddresses = {
      kago = "kago.local";
      mino = "mino.lan";
    };
  in
  flake-parts.lib.mkFlake { inherit inputs; } {
    systems = [ "x86_64-linux" "aarch64-linux" ];

    perSystem = { pkgs, system, ... }: {
      # A shell interface with useful tools for modifying and realizing mynix
      devShells.default = pkgs.mkShell{ #def.devShell
        packages = with pkgs; [
          #def.buildsys
          (writers.writeBashBin "buildsys" ''
            set -e

            function verify_me() {
              read -p "$1 " choice
              case "''${choice,,}" in 
                y|yes ) echo "yes";;
                * ) echo "no";;
              esac
            }

            nixos-rebuild build --flake . --show-trace
            ${lib.getExe pkgs.nvd} diff /run/current-system result

            if [[ "yes" == $(verify_me "Switch?") ]]; then
              sudo nix-env -p /nix/var/nix/profiles/system --set ./result
              sudo result/bin/switch-to-configuration switch
              unlink result
            fi
          '')
          #def.deploysys
          # Build a host here, copy it over ssh and switch it there; for hosts
          # too small to build themselves (kago) or that we'd rather not (mino).
          # The remote user must be a nix trusted-user (nix copy pushes
          # unsigned paths) and able to sudo nix-env + switch-to-configuration
          # at the exact paths below (ada's sudo is scoped to them).
          (writers.writeBashBin "deploysys" ''
            set -euo pipefail

            usage() {
              echo "Usage: deploysys [-y] [-a boot|switch|test] <host> [[user@]address]"
              echo ""
              echo "Builds .#<host> locally, copies it to the host, diffs and switches."
              echo "Address defaults to: ${lib.concatStringsSep ", " (lib.mapAttrsToList (h: a: "${h} -> ${a}") deployAddresses)}"
              exit 1
            }

            yes=; action=switch
            while getopts "ya:" opt; do
              case "$opt" in
                y) yes=1 ;;
                a) action="$OPTARG" ;;
                *) usage ;;
              esac
            done
            shift $((OPTIND - 1))
            [[ $# -ge 1 ]] || usage
            case "$action" in boot|switch|test) ;; *) usage ;; esac

            host="$1"
            case "$host" in
            ${lib.concatStrings (lib.mapAttrsToList (h: a: "  ${h}) address=${a} ;;\n") deployAddresses)}  *) address="$host" ;;
            esac
            target="''${2:-$USER@$address}"

            [[ -d "machines/$host" ]] || { echo "Error: machines/$host does not exist"; exit 1; }

            link="result-$host"
            nix build ".#nixosConfigurations.$host.config.system.build.toplevel" \
              --out-link "$link" --show-trace
            system=$(readlink -f "$link")
            echo "Built $system"

            # nvd goes along so the diff runs against what the host actually runs
            nix copy --no-check-sigs --to "ssh-ng://$target" "$system" ${pkgs.nvd}
            ssh "$target" ${lib.getExe pkgs.nvd} diff /run/current-system "$system"

            if [[ -z "$yes" ]]; then
              read -rp "''${action^} $host? [y/N] " choice || choice=
              [[ "''${choice,,}" == y* ]] || { unlink "$link"; exit 1; }
            fi

            # One session, so a password-prompting sudo asks once
            tty=(); [[ -t 0 ]] && tty=(-t)
            ssh "''${tty[@]}" "$target" "sudo /run/current-system/sw/bin/nix-env -p /nix/var/nix/profiles/system --set $system && sudo $system/bin/switch-to-configuration $action"
            unlink "$link"
          '')
          #def.updatesys
          (writers.writeBashBin "updatesys" ''
            set -e

            nix flake update
          '')
          #def.installer
          (writers.writeBashBin "flash-installer" ''
            set -e

            if [[ -z "$1" ]] || [[ -z "$2" ]]; then
              echo "Usage: flash-installer <hostname> /dev/sdX"
              echo ""
              echo "Available hosts:"
              ls -1 machines/
              echo ""
              echo "Available block devices:"
              lsblk -d -o NAME,SIZE,MODEL | grep -v loop
              exit 1
            fi

            if [[ ! -d "machines/$1" ]]; then
              echo "Error: machines/$1 does not exist"
              exit 1
            fi

            if [[ ! -b "$2" ]]; then
              echo "Error: $2 is not a block device"
              exit 1
            fi

            echo "Building and flashing installer for $1 to $2..."
            nix run .#nixosConfigurations.$1.installer.isoScript -- "$2"
          '')
          #def.cloud-create
          google-cloud-sdk
          (writers.writeBashBin "cloud-create" ''
            set -e

            HOSTNAME="''${1:-cloudtest}"
            ZONE="''${2:-us-west1-b}"
            MACHINE_TYPE="''${3:-e2-medium}"
            DISK_SIZE="''${4:-20GB}"

            if ! ${google-cloud-sdk}/bin/gcloud auth list --filter=status:ACTIVE --format="value(account)" 2>/dev/null | grep -q .; then
              echo "Not authenticated. Run: gcloud auth login"
              exit 1
            fi

            echo "Creating GCE instance: $HOSTNAME"
            echo "  Zone: $ZONE"
            echo "  Type: $MACHINE_TYPE"
            echo "  Disk: $DISK_SIZE"
            echo ""

            ${google-cloud-sdk}/bin/gcloud compute instances create "$HOSTNAME" \
              --zone="$ZONE" \
              --machine-type="$MACHINE_TYPE" \
              --image-family=debian-12 \
              --image-project=debian-cloud \
              --boot-disk-size="$DISK_SIZE" \
              --metadata=enable-oslogin=TRUE

            echo ""
            IP=$(${google-cloud-sdk}/bin/gcloud compute instances describe "$HOSTNAME" \
              --zone="$ZONE" \
              --format='get(networkInterfaces[0].accessConfigs[0].natIP)')
            echo "Instance ready: $IP"
            echo ""
            echo "Next: cloud-deploy $HOSTNAME $IP"
          '')
          #def.cloud-deploy
          (writers.writeBashBin "cloud-deploy" ''
            set -e

            HOSTNAME="''${1}"
            IP="''${2}"

            if [[ -z "$HOSTNAME" ]] || [[ -z "$IP" ]]; then
              echo "Usage: cloud-deploy <hostname> <ip>"
              echo ""
              echo "Deploys a nixosConfiguration to a running VM via nixos-anywhere."
              echo "The VM should be running any Linux distro with root SSH access."
              echo ""
              echo "Available cloud-ready hosts:"
              ls -1 machines/
              exit 1
            fi

            if [[ ! -d "machines/$HOSTNAME" ]]; then
              echo "Error: machines/$HOSTNAME does not exist"
              exit 1
            fi

            echo "Deploying .#$HOSTNAME to $IP via nixos-anywhere..."
            echo ""

            nix run github:nix-community/nixos-anywhere -- \
              --flake ".#$HOSTNAME" \
              "root@$IP"
          '')
          #def.cloud-ssh
          (writers.writeBashBin "cloud-ssh" ''
            HOSTNAME="''${1:-cloudtest}"
            ZONE="''${2:-us-west1-b}"
            USER="''${3:-josh}"

            IP=$(${google-cloud-sdk}/bin/gcloud compute instances describe "$HOSTNAME" \
              --zone="$ZONE" \
              --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null)

            if [[ -z "$IP" ]]; then
              echo "Error: could not find instance $HOSTNAME in zone $ZONE"
              exit 1
            fi

            echo "Connecting to $HOSTNAME ($IP) as $USER..."
            exec ssh "$USER@$IP"
          '')
          #def.cloud-destroy
          (writers.writeBashBin "cloud-destroy" ''
            set -e

            HOSTNAME="''${1:-cloudtest}"
            ZONE="''${2:-us-west1-b}"

            echo "This will DELETE instance: $HOSTNAME (zone: $ZONE)"
            read -p "Continue? [y/N] " confirm
            [[ "''${confirm,,}" != y* ]] && exit 1

            ${google-cloud-sdk}/bin/gcloud compute instances delete "$HOSTNAME" \
              --zone="$ZONE" \
              --quiet

            echo "Instance $HOSTNAME deleted."
          '')
        ];

        shellHook = ''
          echo
          echo "================= mYniX ================="
          echo '- `buildsys`: Build, review, and apply current host'
          echo '- `deploysys [-y] [-a boot|switch|test] <host> [[user@]address]`: Build a host here, copy, review, and apply it there'
          echo '- `updatesys`: Update the flake.lock'
          echo '- `flash-installer <machine> <usbdev>`: Create minimal installer ISO with prebuilt system and write it to USB'
          echo ""
          echo "Cloud:"
          echo '- `cloud-create [host] [zone] [type] [disk]`: Create a GCE VM'
          echo '- `cloud-deploy <host> <ip>`: Deploy NixOS config via nixos-anywhere'
          echo '- `cloud-ssh [host] [zone] [user]`: SSH into a GCE instance'
          echo '- `cloud-destroy [host] [zone]`: Tear down a GCE instance'
          echo
        '';
      };
    };

    flake.combine = {
      domains = {
        "6bit.com" = {
          register = false;
        };
      };
    };

    flake.nixosSystem = nixosSystem;

    flake.seeds = let
      mkSeed = inputs.seed.lib.mkSeed;
      seedEntries = builtins.readDir ./seeds;
      seedNames = builtins.filter
        (name: seedEntries.${name} == "directory" || nixpkgs.lib.hasSuffix ".nix" name)
        (builtins.attrNames seedEntries);
      importSeed = name: let
        clean = nixpkgs.lib.removeSuffix ".nix" name;
      in {
        name = clean;
        value = (import ./seeds/${name}) { inherit mkSeed; name = clean; };
      };
    in builtins.listToAttrs (map importSeed seedNames);

    flake.nixosConfigurations = { #def.nixosConfigurations

      bones = nixosSystem {
        name = "bones";
        system = "x86_64-linux";
        users = { #def.hmUsers
          josh = import ./users/josh;
        };
      };

      kago = nixosSystem {
        name = "kago";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh/server.nix;
        };
        sysmodules = [
          # pkgs.pubsub-publish, for kago-notify (machines/kago/notify.nix)
          { nixpkgs.overlays = [ inputs.pubsub-push.overlays.default ]; }
        ];
      };

      liver = nixosSystem {
        name = "liver";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh/server.nix;
        };
        sysmodules = [
          couchmail.nixosModules.default
          inputs.pubsub-push.nixosModules.prosody
        ];
      };

      mantissa = nixosSystem {
        name = "mantissa";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh;
        };
      };

      mino = nixosSystem {
        name = "mino";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh/server.nix;
        };
        sysmodules = [
          inputs.disko.nixosModules.disko
          inputs.impermanence.nixosModules.impermanence
          # PCP module + package from the unmerged nixpkgs PR (see nixpkgs-pcp
          # input). The module file is imported directly; the package.nix is
          # callPackage'd against OUR nixpkgs (not the PR's prebuilt) so it
          # reuses our systemd/perl/python instead of dragging in a duplicate
          # base toolchain. services.pcp is configured in machines/mino/.
          #
          # python3 is pinned to python312 to match cockpit-bridge's
          # interpreter: Cockpit's metrics-history bridge (pcp.py) does
          # `import cpmapi`, so the libpcp python bindings must be the same ABI
          # cockpit runs (cockpit pins python312; nixpkgs default is 3.13). The
          # C daemons don't care about python version, so one package serves
          # both the daemons and cockpit's bindings (wired in machines/mino/).
          "${inputs.nixpkgs-pcp}/nixos/modules/services/monitoring/pcp.nix"
          ({ pkgs, ... }: {
            services.pcp.package =
              (pkgs.callPackage "${inputs.nixpkgs-pcp}/pkgs/by-name/pc/pcp/package.nix" {
                python3 = pkgs.python312;
              }).overrideAttrs (old: {
                # Cockpit's metrics bridge does `from pcp import pmapi`, whose
                # _find_libpcp() loads libpcp.so via ctypes by bare soname —
                # unresolvable on NixOS (no ldconfig cache) and not reachable
                # via LD_LIBRARY_PATH through cockpit-session's setuid env
                # sanitizing. Hardcode the absolute store path so the binding
                # loads with no env dependency. --replace-fail trips the build
                # if the PR restructures this line, flagging a needed revisit.
                postInstall = (old.postInstall or "") + ''
                  substituteInPlace $out/lib/python*/site-packages/pcp/pmapi.py \
                    --replace-fail 'lib = find_library("pcp")' \
                      'lib = "'"$out"'/lib/libpcp.so"'

                  # The build prefix leaks into pcp.conf: PCP_LOG_DIR etc. point
                  # at $out/var/... instead of the runtime /var. The systemd
                  # units override these via Environment=, but the cockpit
                  # bridge reads /etc/pcp.conf (a symlink to this file) with no
                  # such env, so its source='pcp-archive' history lookup
                  # (PCP_LOG_DIR/pmlogger/<host>) resolves into an empty store
                  # path and the channel dies with not-found. Rewrite the dirs
                  # to runtime paths so every consumer agrees, daemons included.
                  substituteInPlace $out/share/pcp/etc/pcp.conf \
                    --replace-fail "$out/var/log/pcp" "/var/log/pcp" \
                    --replace-fail "$out/var/lib/pcp" "/var/lib/pcp"
                '';
              });
          })
        ];
      };

      signi = nixosSystem {
        name = "signi";
        system = "x86_64-linux";
        users = {
          josh = { imports = [
            ./users/josh/machines/signi
            # Discord → phone while locked (machines/signi/pubsub-push.nix)
            inputs.pubsub-push.homeManagerModules.discord
            nuketown.homeManagerModules.approvalDaemon
            { nuketown.approvalDaemon.enable = true; }
            inputs.seed.homeModules.default
            inputs.seed.homeModules.k3s-rootless
          ]; };
          ada = { lib, ... }: { imports = [
            inputs.seed.homeModules.default
            inputs.seed.homeModules.k3s-rootless
          ];
            virtualisation.containerd.rootless = {
              enable = false;
              nixSnapshotterIntegration = true;
            };
            services.nix-snapshotter.rootless.enable = false;
            services.k3s.rootless = {
              enable = false;
              snapshotter = "nix";
              setKubeConfig = true;
              setEmbeddedContainerd = true;
              extraFlags = [
                "--disable traefik"
                "--disable servicelb"
                "--disable metrics-server"
                "--write-kubeconfig-mode 644"
              ];
            };
            # Workaround: upstream k3s-rootless sets EnvironmentFile=null which
            # home-manager's systemd type rejects. Remove it when not set.
            systemd.user.services.k3s.Service.EnvironmentFile = lib.mkForce [];
          };
        };
        sysmodules = [ #ref.sysmodules
          inputs.impermanence.nixosModules.impermanence
          nuketown.nixosModules.default
          inputs.seed.nixosModules.default
          inputs.seed.nixosModules.persistence
        ];
      };

      seed-dfw-1 = nixosSystem {
        name = "seed-dfw-1";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh/server.nix;
        };
        sysmodules = [
          inputs.disko.nixosModules.disko
          inputs.impermanence.nixosModules.impermanence
          inputs.seed.nixosModules.default
          inputs.seed.nixosModules.persistence
          inputs.seed.nixosModules.controller
          {
            seed.controller.controllerImage = "${inputs.seed.packages.x86_64-linux.controllerImage}";
            seed.controller.hostAgentImage = "${inputs.seed.packages.x86_64-linux.hostAgentImage}";
            seed.controller.poolManager = {
              enable = true;
              poolSize = 4;
              image = "${inputs.seed.packages.x86_64-linux.poolManagerImage}";
            };
          }
        ];
      };

      seed-dfw-2 = nixosSystem {
        name = "seed-dfw-2";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh/server.nix;
        };
        sysmodules = [
          inputs.disko.nixosModules.disko
          inputs.impermanence.nixosModules.impermanence
          inputs.seed.nixosModules.default
          inputs.seed.nixosModules.persistence
        ];
      };

      seed-dfw-3 = nixosSystem {
        name = "seed-dfw-3";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh/server.nix;
        };
        sysmodules = [
          inputs.disko.nixosModules.disko
          inputs.impermanence.nixosModules.impermanence
          inputs.seed.nixosModules.default
          inputs.seed.nixosModules.persistence
        ];
      };

      cloudtest = nixosSystem {
        name = "cloudtest";
        system = "x86_64-linux";
        users = {
          josh = import ./users/josh/server.nix;
        };
        sysmodules = [
          inputs.disko.nixosModules.disko
        ];
      };

      xeeps = nixosSystem {
        name = "xeeps";
        system = "x86_64-linux";
        users = {
          josh = ({...}: {
            imports = [./users/josh ./users/josh/solo.nix];
          });
        };
      };
      
    };
  };
}
