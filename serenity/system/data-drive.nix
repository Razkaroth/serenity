# USB archive/media HDD (BTRFS subvolumes).
#
# The UUID placeholder is replaced by serenity-hdd-migration.sh immediately
# after the drive is formatted, because mkfs.btrfs generates a new UUID.
{ lib, ... }:
let
  hddUuid = "5199cbf4-85ab-4675-b616-ecb107eb11bf";
  hddDevice = "/dev/disk/by-uuid/${hddUuid}";
in
lib.warnIf (hddUuid == ("REPLACE_WITH_" + "BTRFS_UUID"))
  "data-drive.nix: placeholder UUID still present; run serenity-hdd-migration.sh"
  {
    # nixarr media library and torrent workspace.
    fileSystems."/data/media" = {
      device = hddDevice;
      fsType = "btrfs";
      options = [
        "subvol=@media"
        "noatime"
        "nossd"
        "compress=zstd:1"
        "nofail"
        "x-systemd.device-timeout=30s"
      ];
    };

    # Archive entry point. ~/archive is a symlink to this path.
    fileSystems."/home/archive" = {
      device = hddDevice;
      fsType = "btrfs";
      options = [
        "subvol=@archive"
        "noatime"
        "nossd"
        "compress=zstd:3"
        "nofail"
        "x-systemd.device-timeout=30s"
      ];
    };

    # Top-level BTRFS mount for subvolume and snapshot management.
    # noauto: only mounted on demand with `sudo mount /mnt/data-hdd`.
    fileSystems."/mnt/data-hdd" = {
      device = hddDevice;
      fsType = "btrfs";
      options = [
        "subvolid=5"
        "noauto"
        "noatime"
        "nofail"
      ];
    };

    # If the HDD is absent, fail the services instead of writing to the SSD
    # mountpoint underneath.
    systemd.services = lib.genAttrs
      [
        "jellyfin"
        "sonarr"
        "radarr"
        "lidarr"
        "prowlarr"
        "transmission"
      ]
      (name: {
        requires = [ "data-media.mount" ];
        after = [ "data-media.mount" ];
      });

    # Declarative convenience symlink; the migration script also creates it.
    systemd.tmpfiles.rules = [
      "L+ /home/raz/archive - - - - /home/archive"
    ];
  }
