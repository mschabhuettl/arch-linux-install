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

usage() {
  echo "usage: ${0##*/} <host>"
  echo "  host: name of a config in hosts/ (e.g. pc, nb)"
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
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  # shellcheck source=secure-boot.sh
  source "$SCRIPT_DIR/secure-boot.sh"
  require_secure_boot_setup /sys/firmware/efi/efivars
  verbose "Setup Mode confirmed. This install will enroll new Secure Boot keys for $HOST and Microsoft certificates."
fi
require_tools timedatectl nvme python3 jq sgdisk cryptsetup pvcreate vgcreate \
  lvcreate lvreduce mkfs.ext4 mkfs.fat mkswap reflector pacstrap genfstab \
  arch-chroot lsblk udevadm partprobe loadkeys numfmt findmnt vgs blkid
require_vars KEYMAP USERNAME VG_NAME TIMEZONE CACHE_SERVER REFLECTOR_COUNTRIES \
  SANITIZE_TIMEOUT PACSTRAP_PKGS COMMON_PKGS GAMING GAMING_PKGS EXTRA_PKGS \
  AUR_PKGS HOSTNAME SWAP_SIZE ROOT_SIZE UCODE GPU TIMESYNC POWER

# Also rejects unknown values of the host switches before any disk is erased.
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

# --- preflight ---------------------------------------------------------------
# Every later error stops the installation, some of them only in the chroot.
# Check what can be checked from outside while the disks are still untouched:
# all repository and AUR packages and the Oh My Zsh files the setup relies on.
run bash "$SCRIPT_DIR/preflight.sh" "$HOST"

# --- secure erase ------------------------------------------------------------
# nvme-cli 3 groups Identify and Get Log subcommands into plugins.
if nvme id version >/dev/null 2>&1; then
  nvme_list_ns=(id ns-list)
  nvme_id_ctrl=(id ctrl)
  nvme_id_ns=(id ns)
  nvme_sanitize_log=(log sanitize)
else
  nvme_list_ns=(list-ns)
  nvme_id_ctrl=(id-ctrl)
  nvme_id_ns=(id-ns)
  nvme_sanitize_log=(sanitize-log)
fi

check_nvme_sanitize() {
  local device=$1 action=$2 expected_sanact
  local deadline=$(( SECONDS + SANITIZE_TIMEOUT ))
  local output prog_lo prog_hi stat_lo stat_hi cmd_lo cmd_hi sprog sstat status sanact
  case "$action" in
    start-crypto-erase) expected_sanact=4 ;;
    start-block-erase) expected_sanact=2 ;;
    *) die "Unknown sanitize action: $action" ;;
  esac
  while true; do
    # The first eight bytes are SPROG, SSTAT and the initiating command's CDW10.
    if ! output=$(nvme "${nvme_sanitize_log[@]}" "$device" --raw-binary | od -An -tx1); then
      die "Failed to read sanitize log for $device."
    fi
    read -r prog_lo prog_hi stat_lo stat_hi cmd_lo _ _ cmd_hi _ <<< "$output"
    if [[ -z "$cmd_hi" ]]; then
      die "Incomplete sanitize log for $device."
    fi
    sprog=$(( 16#$prog_hi$prog_lo ))
    sstat="0x$stat_hi$stat_lo"
    # An idle SPROG alone also occurs after failure. Check SSTAT and SANACT.
    status=$(( sstat & 0x7 ))
    sanact=$(( 16#$cmd_lo & 0x7 ))
    case "$status" in
      1)
        if (( sprog != 65535 || sanact != expected_sanact )); then
          die "Sanitize log does not confirm $action on $device (SPROG=$sprog, SSTAT=$sstat, SANACT=$sanact)."
        fi
        verbose "$action completed on $device."
        return 0 ;;
      2) ;;  # In progress.
      3) die "Sanitize FAILED on $device (SSTAT=$sstat)." ;;
      *) die "Unexpected sanitize status for $action on $device (SSTAT=$sstat)." ;;
    esac
    if (( SECONDS >= deadline )); then
      die "Sanitize on $device may still be running after ${SANITIZE_TIMEOUT}s. Check its sanitize log before retrying (SPROG=$sprog, SSTAT=$sstat)."
    fi
    verbose "Waiting for sanitize on $device... (SPROG=$sprog, SSTAT=$sstat)"
    sleep 5
  done
}

# Sanitize acts on the subsystem. Accept only a locally attached controller
# for which the selected disk is the sole allocated namespace.
read_erase_plan() {
  local disk=$1 name=${1##*/} subsystem nsid ctrl caps oacs fna sanicap geometry matches=()
  local -n result=$2
  subsystem=$(cat "/sys/class/block/$name/device/subsysnqn")
  nsid=$(cat "/sys/class/block/$name/nsid")
  [[ -n "$subsystem" && "$nsid" =~ ^[1-9][0-9]*$ ]] || die "Cannot identify $disk."
  for ctrl in /sys/class/nvme/nvme*; do
    if [[ -r "$ctrl/subsysnqn" && "$(< "$ctrl/subsysnqn")" == "$subsystem" ]]; then
      matches+=("$ctrl")
    fi
  done
  [[ ${#matches[@]} == 1 ]] || die "Cannot isolate one controller for $disk."
  ctrl=${matches[0]}
  [[ "$(< "$ctrl/transport")" == pcie ]] || die "Refusing subsystem sanitize on a fabric."
  ctrl="/dev/${ctrl##*/}"
  nvme "${nvme_list_ns[@]}" "$ctrl" --all -o json |
    jq -e --argjson id "$nsid" '[.nsid_list[].nsid] == [$id]' >/dev/null ||
    die "Cannot verify a single allocated namespace for $disk. Secure erase can be skipped."
  caps=$(nvme "${nvme_id_ctrl[@]}" "$ctrl" -o json |
    jq -er '[.oacs, .fna, .sanicap] | select(all(.[]; type == "number" and . == floor and . >= 0 and . <= 4294967295)) | @tsv') ||
    die "Cannot read erase capabilities for $disk."
  read -r oacs fna sanicap <<< "$caps"
  (( (oacs & 2) && (fna & 4) )) || die "$disk does not support Format NVM with cryptographic erase."
  (( (sanicap & 3) == 3 )) || die "$disk must support both Sanitize Crypto Erase and Sanitize Block Erase."

  geometry=$(nvme "${nvme_id_ns[@]}" "$disk" -o json |
    jq -er '[.flbas, .dps] | select(all(.[]; type == "number" and . == floor and . >= 0 and . <= 255)) | @tsv') ||
    die "Cannot read the current namespace format for $disk."
  # shellcheck disable=SC2034 # result is a nameref to the caller's variable.
  printf -v result '%s\t%s' "$ctrl" "$geometry"
}

format_nvme() {
  # ERASE already confirmed the selected disk. nvme format --force also drops
  # O_EXCL, so retain our own exclusive namespace claim until nvme exits.
  python3 -I - "$@" <<'PY'
import os
import sys

disk = sys.argv[1]
try:
    claim = os.open(disk, os.O_RDONLY | os.O_EXCL)
except OSError as error:
    sys.exit(f"Cannot exclusively open {disk}: {error.strerror}")
os.set_inheritable(claim, True)
os.execvp("nvme", ["nvme", "format", disk, "--force", *sys.argv[2:]])
PY
}

erase_nvme() {
  local disk=$1 disk_seq=$2 plan=$3 ctrl flbas dps action current_plan
  read -r ctrl flbas dps <<< "$plan"
  # FLBAS encodes the LBA format index in bits 6:5 and 3:0. Preserve the
  # metadata placement and protection information through both formats too.
  local format_args=(--ses=2 "--lbaf=$(( (flbas & 15) | ((flbas & 96) >> 1) ))"
    "--ms=$(( (flbas >> 4) & 1 ))" "--pi=$(( dps & 7 ))" "--pil=$(( (dps >> 3) & 1 ))")
  for action in format start-crypto-erase start-block-erase format; do
    check_confirmed_disk "$disk" "$disk_seq"
    read_erase_plan "$disk" current_plan
    [[ "$current_plan" == "$plan" ]] || die "The confirmed erase plan changed for $disk."
    if [[ "$action" == format ]]; then
      run format_nvme "$disk" "${format_args[@]}"
      run udevadm settle
    else
      run nvme sanitize "$ctrl" -a "$action"
      check_nvme_sanitize "$ctrl" "$action"
    fi
  done
}

lsblk -d -o PATH,SIZE,MODEL,SERIAL
read -r -p "System NVMe namespace: " TARGET_DISK
check_install_disk "$TARGET_DISK"
system_bytes=$(lsblk -bdn -o SIZE "$TARGET_DISK")
# Allow for the ESP, 256 MiB LVM reserve, GPT, LUKS/LVM metadata and home.
root_bytes=$(numfmt --from=iec "$ROOT_SIZE")
swap_bytes=$(numfmt --from=iec "$SWAP_SIZE")
min_bytes=$(( root_bytes + swap_bytes + 1344*1024*1024 ))
(( system_bytes > min_bytes )) || die "System disk too small for this profile's root, swap and home."

disks=("$TARGET_DISK")
declare -A role=(["$TARGET_DISK"]=system) seq erase_plan
if [[ "$HOST" == pc ]]; then
  source "$SCRIPT_DIR/games-drive.sh"
  read -r -p "Separate games NVMe namespace: " GAMES_DISK
  check_games_disk "$GAMES_DISK" "$TARGET_DISK"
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
run mkfs.ext4 -L root "/dev/$VG_NAME/root"
run mkfs.ext4 -L home "/dev/$VG_NAME/home"
run mkswap -L swap "/dev/$VG_NAME/swap"

verbose "Mounting volumes..."
run mount "/dev/$VG_NAME/root" /mnt
run mount --mkdir "/dev/$VG_NAME/home" /mnt/home
run swapon "/dev/$VG_NAME/swap"

verbose "Formatting and mounting the EFI system partition..."
run mkfs.fat -F32 -n ESP "${TARGET_DISK}p2"
run mount -t vfat -o fmask=0137,dmask=0027 --mkdir "${TARGET_DISK}p2" /mnt/boot

# --- package mirrors & base install ------------------------------------------
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  # Both personal systems are installed on the home LAN.
  add_cache_server /etc/pacman.conf install
else
  add_cache_server /etc/pacman.conf
fi

verbose "Updating mirrorlist with reflector."
run reflector --save /etc/pacman.d/mirrorlist --protocol https \
  --country "$REFLECTOR_COUNTRIES" --latest 5 --sort age

verbose "Refreshing package databases..."
run pacman -Syy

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
swap_uuid=$(blkid -s UUID -o value "/dev/$VG_NAME/swap")
[[ -n "$swap_uuid" ]] || die "Cannot identify the target swap LV."
genfstab -U /mnt | awk 'NF && $1 !~ /^#/ && $3 != "swap"' > /mnt/etc/fstab
printf 'UUID=%s\tnone\tswap\tdefaults\t0 0\n' "$swap_uuid" >> /mnt/etc/fstab
run sed -i 's/relatime/noatime/g' /mnt/etc/fstab
run sed -i '/\/boot/ s/fmask=[0-9]\{4\}/fmask=0137/; s/dmask=[0-9]\{4\}/dmask=0027/' /mnt/etc/fstab
verbose "fstab written (noatime, ESP fmask=0137/dmask=0027)."

# --- stage the post-chroot step ----------------------------------------------
STAGE_DIR=/mnt/root/install
verbose "Staging post-chroot files to $STAGE_DIR..."
run install -d -m 700 "$STAGE_DIR"
run install -m 700 "$SCRIPT_DIR/01-post-chroot.sh" "$STAGE_DIR/01-post-chroot.sh"
run install -m 600 "$SCRIPT_DIR/lib.sh" "$STAGE_DIR/lib.sh"
run install -m 600 "$SCRIPT_DIR/defaults.env" "$STAGE_DIR/defaults.env"
run install -m 600 "$HOST_ENV" "$STAGE_DIR/host.env"
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  run install -m 600 "$SCRIPT_DIR/secure-boot.sh" "$STAGE_DIR/secure-boot.sh"
  run install -m 755 "$SCRIPT_DIR/setup-home-cache.sh" "$SCRIPT_DIR/pacman-home-cache" \
    "$SCRIPT_DIR/verify-nas-host-key" "$STAGE_DIR/"
fi
if [[ "$HOST" == pc ]]; then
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
if [[ "$USERNAME" == mss ]]; then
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
      verbose "After the chroot succeeds, run: rm -rf /mnt/root/install && umount -R /mnt && poweroff"
      exit 0 ;;
    *) error_message "Answer y or n." ;;
  esac
done

verbose "Entering chroot to run 01-post-chroot.sh..."
if arch-chroot -S /mnt /root/install/01-post-chroot.sh; then
  run rm -rf "$STAGE_DIR"
  verbose "Removed staging files from /root/install."
else
  error_message "01-post-chroot.sh failed inside the chroot."
  error_message "The staged files are kept at /mnt/root/install."
  error_message "Fix the problem, then continue manually with: arch-chroot -S /mnt"
  error_message "Note: 01-post-chroot.sh is not idempotent; re-run only the missing steps."
  exit 1
fi

verbose "Installation complete."
if read -r -p "Unmount /mnt and power off now? [Y/n] " poweroff_confirm &&
  [[ -z "$poweroff_confirm" || ${poweroff_confirm,,} == y || ${poweroff_confirm,,} == yes ]]; then
  cd /
  run umount -R /mnt
  run poweroff
else
  verbose "To power off later, run: umount -R /mnt && poweroff"
fi
