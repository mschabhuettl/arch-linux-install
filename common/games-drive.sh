#!/bin/bash
# Sourced by the desktop live-ISO installer.

check_games_disk() {
  local disk=$1 system_disk=$2
  [[ "$disk" =~ ^/dev/nvme[0-9]+n[0-9]+$ && -b "$disk" ]] ||
    die "Select a whole NVMe namespace for the games drive."
  [[ ! "$disk" -ef "$system_disk" ]] || die "System and games disks must be different."
  [[ ! -e /dev/mapper/cryptgames ]] || die "The cryptgames mapping is already in use."
  # Refuse mounted filesystems, swap, read-only media and active device-mapper
  # holders. A wiped namespace can have no partition nodes yet.
  if ! lsblk --json --tree -o NAME,TYPE,RO,MOUNTPOINTS "$disk" |
    jq -e '[.. | objects | select(has("type"))] |
      length > 0 and all(.[]; (.type == "disk" or .type == "part") and
      (.ro == false or .ro == 0) and all(.mountpoints[]?; . == null))' >/dev/null; then
    die "Games disk $disk is busy, read-only or could not be inspected."
  fi
}

create_games_drive() {
  local disk=$1 system_disk=$2 expected_seq=$3 part="${1}p1"
  local key=/mnt/etc/luks-keys/cryptgames.key luks_uuid
  check_games_disk "$disk" "$system_disk"
  [[ "$(cat "/sys/class/block/${disk##*/}/diskseq")" == "$expected_seq" ]] ||
    die "Games disk changed after confirmation."
  mountpoint -q /mnt || die "Target root is not mounted."
  [[ ! -e "$key" ]] || die "The target root already contains a games key."
  run sgdisk --clear --new=1:0:0 --typecode=1:8309 --change-name=1:games-luks "$disk"
  run partprobe "$disk"
  run udevadm settle
  [[ -b "$part" ]] || die "Missing games partition $part."

  verbose "Set a new recovery passphrase for the games drive."
  run cryptsetup luksFormat --type luks2 --batch-mode --verify-passphrase "$part"
  run install -d -m 0700 /mnt/etc/luks-keys /mnt/root/luks-backups
  (umask 077; run dd if=/dev/urandom of="$key" bs=64 count=1 iflag=fullblock conv=excl status=none)
  run chmod 0400 "$key"
  verbose "Enter the new games passphrase once to enroll its automatic unlock key."
  run cryptsetup luksAddKey "$part" "$key"
  run cryptsetup open --test-passphrase --key-file "$key" "$part"
  run cryptsetup open --key-file "$key" --allow-discards --perf-no_read_workqueue \
    --perf-no_write_workqueue --persistent "$part" cryptgames

  luks_uuid=$(cryptsetup luksUUID "$part")
  [[ -n "$luks_uuid" ]] || die "Could not read games LUKS UUID."
  (umask 077; run cryptsetup luksHeaderBackup "$part" \
    --header-backup-file "/mnt/root/luks-backups/cryptgames-$luks_uuid.img")
  run mkfs.ext4 -L games -m 0 /dev/mapper/cryptgames
  run mount --mkdir /dev/mapper/cryptgames /mnt/data/games
  # Resolve the games group in the installed system, not on the ISO.
  run arch-chroot /mnt mkdir -p /data/games/SteamLibrary
  run arch-chroot /mnt chown root:games /data/games /data/games/SteamLibrary
  run arch-chroot /mnt chmod 2770 /data/games /data/games/SteamLibrary
  run arch-chroot /mnt setfacl -m g:games:rwx,m::rwx,o::---,d:u::rwx,d:g::rwx,d:g:games:rwx,d:m::rwx,d:o::--- \
    /data/games /data/games/SteamLibrary
  printf '\ncryptgames UUID=%s /etc/luks-keys/cryptgames.key luks\n' "$luks_uuid" >> /mnt/etc/crypttab
  # genfstab runs next, while this filesystem is mounted, and writes its UUID.
}
