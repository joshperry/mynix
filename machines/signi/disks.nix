{
  # Describes the disk as it was laid out by hand at install time, so disko
  # only generates fileSystems and the initrd LUKS entry here; nothing runs
  # its format script against this disk. The partitions are pinned by their
  # existing PARTUUIDs (the partlabels "root"/"ESP" are too generic to trust
  # with a USB disk plugged in). On disk the ESP is the first extent but
  # partition 2, the LUKS partition 1; a fresh disko format would number
  # them in the order listed.
  disko.devices = {
    disk = {
      nvme0n1 = {
        type = "disk";
        device = "/dev/nvme0n1";
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              label = "ESP";
              uuid = "835847f8-fc5c-46a5-94ae-23527c68c340";
              size = "487M";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                extraArgs = [ "-n" "boot" ];
                mountpoint = "/boot";
                # Root-only: the systemd-boot random seed lives here.
                mountOptions = [
                  "fmask=0077"
                  "dmask=0077"
                ];
              };
            };

            root = {
              label = "root";
              uuid = "5bd39434-6fb8-4163-bfde-eeb7a9b676a0";
              size = "100%";
              content = {
                type = "luks";
                name = "mainenc";
                # TRIM reaches the NVMe. It exposes which blocks are free
                # (fill level, fs layout), not contents or key material.
                settings.allowDiscards = true;
                content = {
                  type = "btrfs";
                  subvolumes = {
                    "@nix" = {
                      mountpoint = "/nix";
                      mountOptions = [ "noatime" ];
                    };
                    "@home" = {
                      mountpoint = "/home";
                      mountOptions = [ "noatime" ];
                    };
                    "@persist" = {
                      mountpoint = "/persist";
                      mountOptions = [ "noatime" ];
                    };
                    # nuketown mounts @agents (nuketown.btrfsDevice) and
                    # rolls it back to @agents-blank on every boot.
                    "@agents" = { };
                    "@agents-blank" = { };
                  };
                };
              };
            };
          };
        };
      };
    };

    # Ephemeral root: what should survive is listed in environment.persistence.
    nodev."/" = {
      fsType = "tmpfs";
      mountOptions = [ "noatime" "size=2G" "mode=755" ];
    };
  };

  fileSystems."/persist".neededForBoot = true;
}
