#!/bin/bash
#
# 00-pre-chroot.sh - run from the Arch Linux live ISO.
#
# Usage: ./common/00-pre-chroot.sh <host>        (host: pc | nb | ...)
#
# Secure-erases the selected NVMe drives, partitions the target disk
# (GPT: 1M BIOS boot, 1G ESP, rest LUKS2 + LVM), installs the base system
# and stages 01-post-chroot.sh into the new root at /root/install.
#
# WARNING: destructive. Read the script before running it.

# Variables referenced below are assigned in the sourced env files.
# shellcheck disable=SC2154
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=defaults.env
source "$SCRIPT_DIR/defaults.env"

# Before anything else: never on an installed system, not even as root.
require_live_iso

usage() {
  echo "usage: ${0##*/} <host>"
  echo "  host: name of a config in hosts/ (e.g. pc, nb, nb-nee)"
}

if [[ $# -ne 1 ]]; then
  usage
  exit 1
fi

HOST="$1"
HOST_ENV="$REPO_DIR/hosts/$HOST.env"
if [[ ! -f "$HOST_ENV" ]]; then
  die "Unknown host '$HOST' ($HOST_ENV not found)."
fi
# shellcheck source=/dev/null
source "$HOST_ENV"

require_root
[[ -d /sys/firmware/efi ]] || die "Boot the Arch ISO in UEFI mode for this systemd-boot installation."
if [[ "$SECURE_BOOT" == 1 ]]; then
  # shellcheck source=secure-boot.sh
  source "$SCRIPT_DIR/secure-boot.sh"
  require_secure_boot_setup /sys/firmware/efi/efivars
  verbose "Setup Mode confirmed. This install will enroll new Secure Boot keys for $HOST and Microsoft certificates."
fi
require_tools timedatectl nvme python3 jq sgdisk cryptsetup pvcreate vgcreate \
  lvcreate lvreduce mkfs.ext4 mkfs.fat mkswap reflector pacstrap genfstab \
  arch-chroot lsblk udevadm partprobe loadkeys numfmt findmnt mountpoint vgs blkid swapoff swapon
require_arch_chroot_systemd_run
# Check all settings now, also those that only 01-post-chroot.sh reads: an
# error there would stop the installation after the disks are erased.
validate_profile || die "The settings of host '$HOST' are invalid. Nothing on this machine was changed."
resolve_host_settings

verbose "Installing host '$HOST' ($HOSTNAME)."

if [[ "$HOST" == pc ]]; then
  # Read the physical uplink on the live ISO, before confirming any disk erase.
  require_tools ethtool
  perm_addr=$(LC_ALL=C ethtool -P enp5s0) || die "Cannot read the permanent MAC of enp5s0."
  bridge_mac=${perm_addr##* }
  if [[ ! "$bridge_mac" =~ ^[[:xdigit:]][02468aAcCeE](:[[:xdigit:]]{2}){5}$ || "$bridge_mac" == 00:00:00:00:00:00 ]]; then
    die "enp5s0 did not report a valid permanent unicast MAC."
  fi
  verbose "bridge0 will use the permanent MAC of enp5s0 ($bridge_mac) for DHCP."
fi

# --- timezone / NTP on the live system ---------------------------------------
verbose "Setting up timezone and NTP."
run loadkeys "$KEYMAP"
run timedatectl set-timezone "$TIMEZONE"
run timedatectl set-ntp true

# --- package mirrors ---------------------------------------------------------
# Everything here can fail for reasons outside this machine, so it runs while
# the disks are still untouched.
if [[ "$HOME_CACHE" != static ]]; then
  # These systems are installed on the home LAN.
  add_cache_server_if_reachable /etc/pacman.conf install
else
  add_cache_server_if_reachable /etc/pacman.conf
fi

verbose "Updating mirrorlist with reflector."
run reflector --save /etc/pacman.d/mirrorlist --protocol https \
  --country "$REFLECTOR_COUNTRIES" --latest 5 --sort age

# pacstrap verifies the packages with the keyring of this live system. An
# ISO that is a few weeks old may not know the newest packager keys yet.
verbose "Waiting for the pacman keyring of the live system."
wait_for_live_keyring
verbose "Refreshing package databases and the package signing keys..."
run pacman -Syy --needed --noconfirm archlinux-keyring
if [[ "$SECURE_BOOT" == 1 ]]; then
  verbose "Preparing the firmware's revocation list (dbx) update."
  prepare_dbx_update
fi

# --- preflight ---------------------------------------------------------------
# Every later error stops the installation, some of them only in the chroot.
# Check what can be checked from outside while the disks are still untouched:
# all repository and AUR packages and the Oh My Zsh files the setup relies on.
run bash "$SCRIPT_DIR/preflight.sh" "$HOST"

# --- secure erase ------------------------------------------------------------
# shellcheck source=nvme-erase.sh
source "$SCRIPT_DIR/nvme-erase.sh"

lsblk -d -o PATH,SIZE,MODEL,SERIAL
read -r -p "System NVMe namespace: " TARGET_DISK
check_install_disk "$TARGET_DISK"
system_bytes=$(lsblk -bdn -o SIZE "$TARGET_DISK")
min_bytes=$(min_system_bytes "$ROOT_SIZE" "$SWAP_SIZE" "$HOME_MIN_SIZE") || die "Cannot calculate the minimum system disk size."
[[ $min_bytes =~ ^[1-9][0-9]*$ ]] || die "Invalid minimum system disk size."
(( system_bytes > min_bytes )) || die "System disk $TARGET_DISK has $(numfmt --to=iec "$system_bytes"); needs more than $(numfmt --to=iec "$min_bytes") for root, swap and home."

disks=("$TARGET_DISK")
declare -A role=(["$TARGET_DISK"]=system) seq erase_plan
if [[ "$HOST" == pc ]]; then
  source "$SCRIPT_DIR/games-drive.sh"
  read -r -p "Separate games NVMe namespace: " GAMES_DISK
  check_games_disk "$GAMES_DISK" "$TARGET_DISK"
  # Below 1 GiB, GPT, LUKS2's 16 MiB header and ext4 do not fit a usable filesystem.
  games_min_bytes=$(( 1024*1024*1024 ))
  games_bytes=$(lsblk -bdn -o SIZE "$GAMES_DISK")
  (( games_bytes >= games_min_bytes )) || die "Games disk $GAMES_DISK needs at least 1 GiB."
  disks+=("$GAMES_DISK")
  role[$GAMES_DISK]=games
fi
for disk in "${disks[@]}"; do
  seq[$disk]=$(cat "/sys/class/block/${disk##*/}/diskseq")
  [[ ${seq[$disk]} =~ ^[0-9]+$ ]] || die "Cannot identify $disk."
  read -r -p "Four-step hardware erase for ${role[$disk]} disk $disk? [Y/n] " confirm
  case "${confirm,,}" in
    ''|y|yes)
      read_erase_plan "$disk" plan
      erase_plan[$disk]=$plan
      ;;
    n|no) erase_plan[$disk]=skip ;;
    *) die "Invalid answer." ;;
  esac
done

# Check names used later by mount, cryptsetup and LVM before erasing a disk.
mounts=$(findmnt -rn -o TARGET)
if grep -Eq '^/mnt(/|$)' <<< "$mounts"; then
  die "Unmount filesystems at or below /mnt before starting the installer."
fi
[[ ! -e /dev/mapper/cryptlvm ]] || die "The cryptlvm mapping is already in use."
volume_groups=$(vgs --noheadings -o vg_name)
if awk -v name="$VG_NAME" '$1 == name { found=1 } END { exit !found }' <<< "$volume_groups"; then
  die "Volume group $VG_NAME already exists on the live system."
fi

verbose "All data on the following disks will be lost:"
for disk in "${disks[@]}"; do
  if [[ "${erase_plan[$disk]}" == skip ]]; then
    verbose "${role[$disk]} disk: skip hardware erase, recreate disk layout"
  else
    verbose "${role[$disk]} disk: Format (SES=2) -> Sanitize Crypto Erase -> Sanitize Block Erase -> Format (SES=2)"
  fi
  lsblk -d -o PATH,SIZE,MODEL,SERIAL "$disk"
done
verbose "At the end of installation, all existing UEFI boot entries on this machine (including other disks, Windows, USB and network boot) will be replaced by systemd-boot and its fallback if provided."
read -r -p "Type ERASE to confirm this plan: " confirm
[[ "$confirm" == ERASE ]] || die "Aborted by user."
run swapoff -a
active_swap=$(swapon --noheadings --show=NAME) || die "Cannot list active swap."
[[ -z $active_swap ]] || die "Swap is still active after swapoff -a."
# From here on, an error or Ctrl-C leaves the target partly set up.
cleanup_hint() {
  local status=$? stage=''
  (( status )) || return 0
  if [[ ${chroot_complete:-0} == 1 ]]; then
    if [[ ${dbx_pending:-0} == 1 ]]; then
      error_message "The installation is complete except for the firmware's revocation list (dbx), see the message above. Finish by hand: unmount with umount -R /mnt if /mnt is still mounted, then poweroff"
    else
      error_message "The installation is complete. Only unmounting or power-off failed. Finish by hand: unmount with umount -R /mnt if /mnt is still mounted, then poweroff"
    fi
    return 0
  fi
  if [[ -n ${STAGE_DIR:-} && -f $STAGE_DIR/stage ]]; then
    stage=$(cat "$STAGE_DIR/stage" 2>/dev/null) || stage=''
  fi
  case "$stage" in
    secure-boot)
      error_message "The new loader is registered and old boot entries are still present. Secure Boot setup failed. Keep the target mounted and keep the generated keys. Inspect the enrollment before powering off. See README: Secure Boot, 'If enrollment or readback fails'."
      return 0
      ;;
    old-entries)
      error_message "The new loader is registered, but removing old boot entries failed. Keep the target mounted and inspect efibootmgr -v. See README: What the scripts do, 'If removal fails'."
      return 0
      ;;
  esac
  error_message "The installation stopped. The way on is a new run from the start. Release the target first (a command for something that is not open fails harmlessly):"
  cleanup_commands "$HOST" | sed 's/^/  /'
}
trap cleanup_hint EXIT
for disk in "${disks[@]}"; do
  check_confirmed_disk "$disk" "${seq[$disk]}"
done
for disk in "${disks[@]}"; do
  if [[ "${erase_plan[$disk]}" != skip ]]; then
    erase_nvme "$disk" "${seq[$disk]}" "${erase_plan[$disk]}"
  fi
done
check_confirmed_disk "$TARGET_DISK" "${seq[$TARGET_DISK]}"
verbose "Partitioning $TARGET_DISK..."
run sgdisk -o "$TARGET_DISK"
run sgdisk -n 1:0:+1M -t 1:ef02 "$TARGET_DISK"
verbose "Created BIOS boot partition (1M, type ef02)."
run sgdisk -n 2:0:+1G -t 2:ef00 "$TARGET_DISK"
verbose "Created EFI system partition (1G, type ef00)."
run sgdisk -n 3:0:0 -t 3:8309 "$TARGET_DISK"
verbose "Created LUKS partition (remaining space, type 8309)."
run sync
# sgdisk only asks the kernel to re-read the partition table; udev creates the
# /dev/...p3 node asynchronously. Wait for it, otherwise cryptsetup below can
# race ahead and fail with "device does not exist" on a freshly wiped disk.
run partprobe "$TARGET_DISK"
run udevadm settle
if [[ ! -b "${TARGET_DISK}p3" ]]; then
  die "Partition node ${TARGET_DISK}p3 did not appear after partitioning."
fi
verbose "Partitioning of $TARGET_DISK complete."

# --- LUKS + LVM --------------------------------------------------------------
verbose "Setting up LVM on LUKS..."
verbose "Enter the system passphrase once to set it, then again to unlock the volume."
check_confirmed_disk "$TARGET_DISK" "${seq[$TARGET_DISK]}"
run cryptsetup luksFormat --type luks2 --batch-mode "${TARGET_DISK}p3"
# --persistent writes the flags into the LUKS2 header, so sd-encrypt applies
# them automatically on every boot (TRIM through dm-crypt + NVMe performance).
run cryptsetup open "${TARGET_DISK}p3" cryptlvm \
  --allow-discards --perf-no_read_workqueue --perf-no_write_workqueue --persistent
verbose "Opened LUKS container (discard + no-workqueue flags persisted)."

run pvcreate /dev/mapper/cryptlvm
run vgcreate "$VG_NAME" /dev/mapper/cryptlvm
run lvcreate -L "$SWAP_SIZE" -n swap "$VG_NAME"
run lvcreate -L "$ROOT_SIZE" -n root "$VG_NAME"
run lvcreate -l 100%FREE -n home "$VG_NAME"
# Keep 256M unallocated in the VG so e2scrub_all can create snapshots.
run lvreduce -f -L -256M "$VG_NAME/home"

verbose "Formatting logical volumes..."
# These devices were just created by the installer under the confirmed erase.
# Without -F, mke2fs can prompt on a terminal when random data in the new
# LUKS mapping looks like known data. One -F still refuses mounted devices.
run mkfs.ext4 -F -L root "/dev/$VG_NAME/root"
run mkfs.ext4 -F -L home "/dev/$VG_NAME/home"
run mkswap -L swap "/dev/$VG_NAME/swap"

verbose "Mounting volumes..."
run mount "/dev/$VG_NAME/root" /mnt
run mount --mkdir "/dev/$VG_NAME/home" /mnt/home
run swapon "/dev/$VG_NAME/swap"

verbose "Formatting and mounting the EFI system partition..."
check_confirmed_disk "$TARGET_DISK" "${seq[$TARGET_DISK]}" identity-only
run mkfs.fat -F32 -n ESP "${TARGET_DISK}p2"
run mount -t vfat -o fmask=0137,dmask=0027 --mkdir "${TARGET_DISK}p2" /mnt/boot

# --- base install ------------------------------------------------------------
verbose "Installing the base system with pacstrap..."
run pacstrap -K /mnt "${HOST_PACSTRAP_PKGS[@]}"

# The header backup protects against a damaged header only once it is copied
# off this disk. The end of the installation reminds you of that.
system_luks_uuid=$(cryptsetup luksUUID "${TARGET_DISK}p3")
[[ -n "$system_luks_uuid" ]] || die "Could not read the system LUKS UUID."
run install -d -m 0700 /mnt/root/luks-backups
(umask 077; run cryptsetup luksHeaderBackup "${TARGET_DISK}p3" \
  --header-backup-file "/mnt/root/luks-backups/cryptlvm-$system_luks_uuid.img")

if [[ "$HOST" == pc ]]; then
  create_games_drive "$GAMES_DISK" "$TARGET_DISK" "${seq[$GAMES_DISK]}"
fi

# --- fstab -------------------------------------------------------------------
verbose "Generating fstab..."
# genfstab enumerates swap for the whole live system. Keep the filesystems
# mounted under /mnt and add only the swap LV created for this installation.
swap_uuid=$(device_tag UUID "/dev/$VG_NAME/swap")
genfstab -U /mnt | awk 'NF && $1 !~ /^#/ && $3 != "swap"' > /mnt/etc/fstab
printf 'UUID=%s\tnone\tswap\tdefaults\t0 0\n' "$swap_uuid" >> /mnt/etc/fstab
run sed -i 's/relatime/noatime/g' /mnt/etc/fstab
run sed -i '/\/boot/ s/fmask=[0-9]\{4\}/fmask=0137/; s/dmask=[0-9]\{4\}/dmask=0027/' /mnt/etc/fstab
if [[ "$HOST" == pc ]]; then
  set_games_fstab_options /mnt/etc/fstab
fi
verbose "fstab written (noatime, ESP fmask=0137/dmask=0027)."

# --- stage the post-chroot step ----------------------------------------------
STAGE_DIR=/mnt/root/install
verbose "Staging post-chroot files to $STAGE_DIR..."
run install -d -m 700 "$STAGE_DIR"
run install -m 700 "$SCRIPT_DIR/01-post-chroot.sh" "$STAGE_DIR/01-post-chroot.sh"
run install -m 600 "$SCRIPT_DIR/lib.sh" "$STAGE_DIR/lib.sh"
run install -m 600 "$SCRIPT_DIR/defaults.env" "$STAGE_DIR/defaults.env"
run install -m 600 "$HOST_ENV" "$STAGE_DIR/host.env"
if [[ "$SECURE_BOOT" == 1 ]]; then
  run install -m 600 "$SCRIPT_DIR/secure-boot.sh" "$STAGE_DIR/secure-boot.sh"
fi
if [[ "$HOME_CACHE" != static ]]; then
  run install -m 755 "$SCRIPT_DIR/setup-home-cache.sh" "$SCRIPT_DIR/pacman-home-cache" \
    "$SCRIPT_DIR/verify-nas-host-key" "$STAGE_DIR/"
fi
if [[ "$HOME_CACHE" == transfer ]]; then
  run install -m 755 "$SCRIPT_DIR/pacman-home-cache-monitor" "$STAGE_DIR/"
  run install -m 644 "$SCRIPT_DIR/pacman-home-cache-monitor.service" "$STAGE_DIR/"
fi
# Include only the layers selected for this installation. Archive private
# modes for new files and preserve the executable bit of tracked scripts.
for layer in common user; do
  case "$layer" in
    common) source_dir="$REPO_DIR/home/common" ;;
    user)   source_dir="$REPO_DIR/home/users/$USERNAME" ;;
  esac
  if [[ -d "$source_dir" ]]; then
    run tar --create --file="$STAGE_DIR/home-$layer.tar" --mode='go-rwx' \
      --directory="$source_dir" .
  fi
done
# Only repository-maintained system files go to /etc.
for source_dir in "$REPO_DIR/system/users/$USERNAME" "$REPO_DIR/system/hosts/$HOST"; do
  if [[ -d "$source_dir" ]]; then
    run install -d -m 700 "$STAGE_DIR/etc"
    run cp -R "$source_dir/." "$STAGE_DIR/etc/"
  fi
done
if [[ "$HOST" == pc ]]; then
  profiles_dir="$STAGE_DIR/etc/NetworkManager/system-connections"
  for profile in "$profiles_dir"/*.nmconnection; do
    IFS= read -r profile_uuid < /proc/sys/kernel/random/uuid
    sed -i '/^\[connection\]$/a uuid='"$profile_uuid" "$profile"
  done
  bridge_profile="$profiles_dir/bridge0.nmconnection"
  [[ -f "$bridge_profile" ]] || die "Missing bridge0 profile."
  printf '\n[ethernet]\ncloned-mac-address=%s\n' "$bridge_mac" >> "$bridge_profile"

  # Store pool identities with the staged files so retries reuse the same UUIDs.
  pool_dir="$STAGE_DIR/etc/libvirt/storage"
  run mkdir -p "$pool_dir"
  for pool in default ISOs VMs; do
    case "$pool" in
      default) target=/var/lib/libvirt/images ;;
      ISOs)    target="/home/$USERNAME/VMs/isos" ;;
      VMs)     target="/home/$USERNAME/VMs/disks" ;;
    esac
    IFS= read -r pool_uuid < /proc/sys/kernel/random/uuid
    cat > "$pool_dir/$pool.xml" <<EOF
<pool type='dir'>
  <name>$pool</name>
  <uuid>$pool_uuid</uuid>
  <target><path>$target</path></target>
</pool>
EOF
  done
fi
if personal_user; then
  run install -m 600 "$SCRIPT_DIR/setup-zsh.sh" "$STAGE_DIR/setup-zsh.sh"
fi
cat > "$STAGE_DIR/state.env" <<EOF
# Generated by 00-pre-chroot.sh
TARGET_DISK="$TARGET_DISK"
HOST="$HOST"
EOF
verbose "Staged 01-post-chroot.sh, lib.sh, env files and state.env."

# --- hand over to the chroot -------------------------------------------------
while true; do
  read -r -p "Run 01-post-chroot.sh inside arch-chroot now? [Y/n] " chroot_confirm
  case "${chroot_confirm,,}" in
    ''|y|yes) break ;;
    n|no)
      verbose "Manual mode. To continue:"
      verbose "  arch-chroot -S /mnt /root/install/01-post-chroot.sh"
      if [[ "$SECURE_BOOT" == 1 ]]; then
        verbose "After the chroot succeeds, fill the revocation list (dbx) from this live system:"
        verbose "  fwupdtool get-devices --plugins uefi-dbx shows the Device ID; then run fwupdtool update DEVICE-ID."
        verbose "  fwupdtool get-updates DEVICE-ID must then report no update."
      fi
      verbose "After the chroot succeeds, run: rm -rf /mnt/root/install && umount -R /mnt && poweroff"
      exit 0 ;;
    *) error_message "Answer y or n." ;;
  esac
done

verbose "Entering chroot to run 01-post-chroot.sh..."
if arch-chroot -S /mnt /root/install/01-post-chroot.sh; then
  chroot_complete=1
  run rm -rf "$STAGE_DIR"
  verbose "Removed staging files from /root/install."
else
  error_message "01-post-chroot.sh failed inside the chroot."
  if [[ ! -f $STAGE_DIR/stage ]]; then
    error_message "01-post-chroot.sh cannot be run a second time on this target."
  fi
  exit 1
fi

if [[ "$SECURE_BOOT" == 1 ]]; then
  verbose "Filling the firmware's revocation list (dbx)."
  dbx_pending=1
  update_dbx /sys/firmware/efi/efivars
  dbx_pending=0
fi

verbose "Installation complete."
if read -r -p "Unmount /mnt and power off now? [Y/n] " poweroff_confirm &&
  [[ -z "$poweroff_confirm" || ${poweroff_confirm,,} == y || ${poweroff_confirm,,} == yes ]]; then
  cd /
  unmount_target /mnt || die "Could not unmount /mnt. The installation is complete; see the list above."
  run poweroff
else
  verbose "To power off later, run: umount -R /mnt && poweroff"
fi
