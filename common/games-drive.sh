#!/bin/bash
# Sourced by the desktop live-ISO installer.

check_games_disk() {
  local disk=$1 system_disk=$2
  check_install_disk "$disk"
  [[ ! "$disk" -ef "$system_disk" ]] || die "System and games disks must be different."
  [[ ! -e /dev/mapper/cryptgames ]] || die "The cryptgames mapping is already in use."
}

# Without the games disk, the system must still boot: nofail keeps a missing
# disk from stopping the boot in emergency mode, and the device timeouts keep
# the boot from waiting 90 seconds for a disk that is not there. The
# filesystem only appears after the unlock, which takes a few seconds, so its
# timeout is the longer one.
GAMES_CRYPTTAB_OPTIONS=nofail,x-systemd.device-timeout=10s
GAMES_FSTAB_OPTIONS=nofail,x-systemd.device-timeout=30s

# Print the crypttab line of the games disk with the given LUKS UUID.
games_crypttab_line() {
  printf 'cryptgames UUID=%s /etc/luks-keys/cryptgames.key luks,headless=yes,%s\n' "$1" "$GAMES_CRYPTTAB_OPTIONS"
}

# Add the options to the /data/games line that genfstab wrote. All other
# lines stay as they are.
set_games_fstab_options() {
  local fstab=$1 tmp
  tmp=$(mktemp "$fstab.XXXXXX")
  if ! awk -v options="$GAMES_FSTAB_OPTIONS" '
    BEGIN { OFS = "\t" }
    $1 !~ /^#/ && $2 == "/data/games" { $4 = $4 "," options; found++ }
    { print }
    END { exit found != 1 }
  ' "$fstab" > "$tmp"; then
    rm -f -- "$tmp"
    die "Expected one /data/games line in $fstab."
  fi
  chmod --reference="$fstab" "$tmp"
  mv -f -- "$tmp" "$fstab"
}

create_games_drive() {
  local disk=$1 system_disk=$2 expected_seq=$3 part="${1}p1"
  local key=/mnt/etc/luks-keys/cryptgames.key luks_uuid
  [[ ! -e /dev/mapper/cryptgames && ! "$disk" -ef "$system_disk" ]] ||
    die "Games target unavailable or mapping already open."
  check_confirmed_disk "$disk" "$expected_seq"
  mountpoint -q /mnt || die "Target root is not mounted."
  [[ ! -e "$key" && ! -L "$key" ]] || die "The target root already contains a games key."
  # Create and persist the sole unlock credential on the encrypted system root.
  run install -d -m 0700 /mnt/etc/luks-keys /mnt/root/luks-backups
  (umask 077; run dd if=/dev/urandom of="$key" bs=64 count=1 iflag=fullblock conv=excl status=none)
  [[ "$(stat -c %s "$key")" == 64 ]] || die "Incomplete games keyfile."
  run chmod 0400 "$key"
  run sync -f "$key"

  run sgdisk --clear --new=1:0:0 --typecode=1:8309 --change-name=1:games-luks "$disk"
  run partprobe "$disk"
  run udevadm settle
  [[ -b "$part" ]] || die "Missing games partition $part."

  check_confirmed_disk "$disk" "$expected_seq"
  run cryptsetup luksFormat --type luks2 --batch-mode --key-file "$key" "$part"
  run cryptsetup open --test-passphrase --key-file "$key" "$part"
  run cryptsetup open --key-file "$key" --allow-discards --perf-no_read_workqueue \
    --perf-no_write_workqueue --persistent "$part" cryptgames

  luks_uuid=$(cryptsetup luksUUID "$part")
  [[ -n "$luks_uuid" ]] || die "Could not read games LUKS UUID."
  (umask 077; run cryptsetup luksHeaderBackup "$part" \
    --header-backup-file "/mnt/root/luks-backups/cryptgames-$luks_uuid.img")
  # This device was just created by the installer under the confirmed erase.
  # Without -F, mke2fs can prompt on a terminal when random data in the new
  # LUKS mapping looks like known data. One -F still refuses mounted devices.
  check_confirmed_disk "$disk" "$expected_seq" identity-only
  run mkfs.ext4 -F -L games -m 0 /dev/mapper/cryptgames
  # Nothing may write into the bare mount point while the disk is missing,
  # not even root, or the files would hide below the next mount.
  run install -d -m 0755 /mnt/data
  run install -d -m 0000 /mnt/data/games
  run chattr +i /mnt/data/games
  run mount /dev/mapper/cryptgames /mnt/data/games
  # Resolve the games group in the installed system, not on the ISO.
  run arch-chroot /mnt chown root:games /data/games
  run arch-chroot /mnt chmod 2770 /data/games
  run arch-chroot /mnt setfacl -m g:games:rwx,m::rwx,o::---,d:u::rwx,d:g::rwx,d:g:games:rwx,d:m::rwx,d:o::--- \
    /data/games
  run arch-chroot /mnt mkdir -p /data/games/SteamLibrary
  { echo; games_crypttab_line "$luks_uuid"; } >> /mnt/etc/crypttab
  # genfstab runs next, while this filesystem is mounted, and writes its UUID.
  # 00-pre-chroot.sh then adds the mount options with set_games_fstab_options.
}
