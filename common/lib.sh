#!/bin/bash
# lib.sh - shared helpers for the Arch install scripts.
# Sourced by 00-pre-chroot.sh and 01-post-chroot.sh; not meant to be executed.

# CACHE_SERVER is provided by defaults.env, sourced by the calling script.
# shellcheck disable=SC2154

verbose() {
  echo -e "\033[1;32m[INFO]\033[0m $1"
}

error_message() {
  echo -e "\033[1;31m[ERROR]\033[0m $1"
}

die() {
  error_message "$1"
  exit 1
}

# Run a plain command, logging it first. The `if !` guard works together with
# `set -e`: without it the shell would exit on failure before we could print
# a useful error message. Not for pipelines or redirections.
run() {
  verbose "Executing: $*"
  if ! "$@"; then
    error_message "Command failed -> $*"
    exit 1
  fi
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    die "This script must be run as root."
  fi
}

require_tools() {
  local tool
  for tool in "$@"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      die "Required tool '$tool' not found. On the live ISO: pacman -Sy $tool"
    fi
  done
}

# Fail early if a variable from the env files is missing (works for arrays too).
require_vars() {
  local var
  for var in "$@"; do
    if ! declare -p "$var" >/dev/null 2>&1; then
      die "Required variable '$var' is not set. Check defaults.env / host env."
    fi
  done
}

# Translate the switches of the host env into packages, initramfs modules and
# kernel options, and collect the packages of both installation steps.
# preflight.sh resolves the same lists before any disk is erased.
# shellcheck disable=SC2034 # The install scripts read these variables.
resolve_host_settings() {
  case "$UCODE" in
    amd|intel) ;;
    *) die "Unknown UCODE '$UCODE' (expected amd or intel)." ;;
  esac

  case "$GPU" in
    nvidia)
      GPU_PKGS=(nvidia-open-dkms)
      GPU_MODULES=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)
      GPU_CMDLINE="nvidia_drm.modeset=1 nvidia_drm.fbdev=1"
      # The kms hook must be omitted with the NVIDIA driver.
      USE_KMS_HOOK=0
      ;;
    amdgpu)
      GPU_PKGS=(mesa)
      GPU_MODULES=(amdgpu)
      GPU_CMDLINE=""
      USE_KMS_HOOK=1
      ;;
    intel)
      GPU_PKGS=(mesa)
      GPU_MODULES=(i915)
      GPU_CMDLINE=""
      USE_KMS_HOOK=1
      ;;
    *)
      die "Unknown GPU '$GPU' (expected nvidia, amdgpu or intel)."
      ;;
  esac

  case "$POWER" in
    ppd) POWER_PKGS=(power-profiles-daemon) ;;
    tuned) POWER_PKGS=(tuned) ;;
    tlp) POWER_PKGS=(tlp) ;;
    *)   die "Unknown POWER '$POWER' (expected ppd, tuned or tlp)." ;;
  esac

  case "$TIMESYNC" in
    timesyncd) TIMESYNC_PKGS=() ;;
    chrony)    TIMESYNC_PKGS=(chrony) ;;
    *)         die "Unknown TIMESYNC '$TIMESYNC' (expected timesyncd or chrony)." ;;
  esac

  # pacstrap in 00-pre-chroot.sh.
  HOST_PACSTRAP_PKGS=("${PACSTRAP_PKGS[@]}")
  if [[ "$HOST" == pc ]]; then
    # setfacl for the games disk and the VM directories.
    HOST_PACSTRAP_PKGS+=(acl)
  fi
  HOST_PACSTRAP_PKGS+=("${UCODE}-ucode")
  # The single pacman transaction in 01-post-chroot.sh.
  HOST_CHROOT_PKGS=("${COMMON_PKGS[@]}" "${GPU_PKGS[@]}" "${POWER_PKGS[@]}" "${TIMESYNC_PKGS[@]}" "${EXTRA_PKGS[@]}")
  if [[ "$GAMING" == 1 ]]; then
    HOST_CHROOT_PKGS+=("${GAMING_PKGS[@]}")
  fi
}

# Add the multilib repository to a pacman.conf that does not have it yet.
enable_multilib() {
  local conf=$1
  if ! pacman-conf --config "$conf" --repo-list | grep -Fx multilib > /dev/null; then
    cat >> "$conf" <<'EOF'

[multilib]
Include = /etc/pacman.d/mirrorlist
EOF
  fi
}

# Keep managed entries in sync when retrying or changing the live ISO profile.
add_cache_server() {
  local conf=$1 mode=${2:-static} tmp
  tmp=$(mktemp "${conf}.XXXXXX")
  awk -v shared="$CACHE_SERVER" -v pc="$PC_CACHE_SERVER" -v mode="$mode" '
    BEGIN {
      old_include = "/etc/pacman.d/home-wifi-cache/*/cache.conf"
      home_include = "/etc/pacman.d/home-network-cache/*/cache.conf"
    }
    function value(line) {
      sub(/^[^=]*=[[:blank:]]*/, "", line)
      sub(/[[:blank:]]+$/, "", line)
      return line
    }
    /^[[:blank:]]*\[/ {
      managed = /^[[:blank:]]*\[(core|extra)\][[:blank:]]*$/ ||
                (mode != "static" && /^[[:blank:]]*\[multilib\][[:blank:]]*$/)
      print
      if (managed && mode == "home-network") print "Include = " home_include
      if (managed && (mode == "static" || mode == "install")) print "CacheServer = " shared
      next
    }
    managed && /^[[:blank:]]*Include[[:blank:]]*=/ {
      path = value($0)
      if (path == old_include || path == home_include) next
    }
    managed && /^[[:blank:]]*CacheServer[[:blank:]]*=/ {
      url = value($0)
      if (url == shared || (mode != "static" && url == pc)) next
    }
    { print }
  ' "$conf" > "$tmp"
  chmod --reference="$conf" "$tmp"
  mv -f -- "$tmp" "$conf"
}

check_install_disk() {
  local disk=$1
  [[ "$disk" =~ ^/dev/nvme[0-9]+n[0-9]+$ && -b "$disk" ]] ||
    die "Select a whole NVMe namespace."
  # Refuse mounted filesystems, swap, read-only media and active device-mapper
  # holders. A wiped namespace can have no partition nodes yet.
  if ! lsblk --json --tree -o NAME,TYPE,RO,MOUNTPOINTS "$disk" |
    jq -e '[.. | objects | select(has("type"))] |
      length > 0 and all(.[]; (.type == "disk" or .type == "part") and
      (.ro == false or .ro == 0) and all(.mountpoints[]?; . == null))' >/dev/null; then
    die "Disk $disk is busy, read-only or could not be inspected."
  fi
}

check_confirmed_disk() {
  local disk=$1 expected_seq=$2
  check_install_disk "$disk"
  [[ "$(cat "/sys/class/block/${disk##*/}/diskseq")" == "$expected_seq" ]] ||
    die "The disk at $disk changed after confirmation."
}

# Kernel packages with a unified kernel image (UKI) on the ESP. Each image
# holds its kernel, initramfs, microcode and command line under one
# signature. systemd-boot starts the first and offers linux-lts as fallback.
UKI_KERNELS=(linux linux-lts)

# Print the UKI path of a kernel package, relative to the ESP mount point.
uki_path() {
  printf 'EFI/Linux/arch-%s.efi\n' "$1"
}

# Write the kernel command line, the mkinitcpio presets and the boot loader
# configuration for the unified kernel images.
configure_uki() {
  local root=$1 esp=$2 cmdline=$3 kernel first
  install -d -m 755 "$root/etc/kernel" "$root/etc/mkinitcpio.d" "$esp/EFI/Linux" "$esp/loader"
  # mkinitcpio would otherwise embed /proc/cmdline, here that of the live ISO.
  printf '%s\n' "$cmdline" > "$root/etc/kernel/cmdline"
  for kernel in "${UKI_KERNELS[@]}"; do
    cat > "$root/etc/mkinitcpio.d/$kernel.preset" <<EOF
# mkinitcpio preset for the '$kernel' package, written by the installer.
# The UKI embeds the command line from /etc/kernel/cmdline. pacman still
# copies the bare kernel to ALL_kver, but only the UKI gets signed.
ALL_kver="/boot/vmlinuz-$kernel"
PRESETS=('default')
default_uki="/boot/$(uki_path "$kernel")"
EOF
  done
  first=$(uki_path "${UKI_KERNELS[0]}")
  cat > "$esp/loader/loader.conf" <<EOF
default  ${first##*/}
timeout  0
console-mode max
editor   no
EOF
}

# Print "name/version" of the DKMS module that a dkms.conf describes.
dkms_module_id() (
  set +eu
  # dkms.conf is a shell fragment, and dkms reads it the same way.
  # shellcheck source=/dev/null
  source "$1" > /dev/null 2>&1
  [[ -n "$PACKAGE_NAME" && -n "$PACKAGE_VERSION" ]] || exit 1
  printf '%s/%s\n' "$PACKAGE_NAME" "$PACKAGE_VERSION"
)

# pacman only prints errors of its hooks and continues. Check that DKMS
# installed every module with sources in SOURCE_TREE for every kernel that has
# headers in MODULES_DIR. The module list comes from the sources, so a module
# that DKMS never registered counts as missing too.
check_dkms_modules() {
  local source_tree=${1:-/usr/src} modules_dir=${2:-/usr/lib/modules}
  local conf build kver module line installed result=0
  local -a modules=() kernels=()
  for conf in "$source_tree"/*/dkms.conf; do
    [[ -f "$conf" ]] || continue
    if module=$(dkms_module_id "$conf"); then
      modules+=("$module")
    else
      error_message "Cannot read the module name and version from $conf."
      result=1
    fi
  done
  for build in "$modules_dir"/*/build; do
    [[ -e "$build" ]] || continue
    kver=${build%/build}
    kernels+=("${kver##*/}")
  done
  for module in "${modules[@]}"; do
    for kver in "${kernels[@]}"; do
      # dkms prints "name/version, kernel, arch: installed", possibly with a
      # note after it, or "name/version: added" without a build for the kernel.
      installed=false
      while IFS= read -r line; do
        if [[ "$line" == "$module, $kver, "*': installed'* ]]; then
          installed=true
        fi
      done < <(dkms status "$module" -k "$kver" 2> /dev/null)
      if ! "$installed"; then
        error_message "DKMS did not install $module for kernel $kver."
        result=1
      fi
    done
  done
  return "$result"
}

firmware_has_loader() {
  LC_ALL=C awk -v uuid="$1" -v registered="$2" '
    /^BootOrder:/ { order = tolower($2) }
    /^Boot[[:xdigit:]]{4}[*[:space:]]/ {
      count++
      if (substr($0, 9, 1) != "*") next
      path = tolower($0)
      if (index(path, "\t")) path = substr(path, index(path, "\t") + 1)
      if (!match(path, /hd\([0-9]+,gpt,/)) next
      path = substr(path, RSTART + RLENGTH)
      if (index(path, tolower(uuid) ",") != 1) next
      if (!sub(/^[^)]*\)\//, "", path)) next
      sub(/[[:space:]].*$/, "", path)
      # efibootmgr prints either File(\path) or the bare EFI path.
      if (path ~ /^file\(.*\)$/) path = substr(path, 6, length(path) - 6)
      id = tolower(substr($0, 5, 4))
      if (path == "\\efi\\systemd\\systemd-bootx64.efi")
        primary = id
      else if (path == "\\efi\\systemd\\systemd-boot-fallbackx64.efi")
        fallback = id
    }
    END {
      expected = primary
      if (fallback != "") expected = primary "," fallback
      exit !(primary != "" && count == registered &&
             count == (fallback == "" ? 1 : 2) && order == expected)
    }
  '
}

replace_firmware_boot_entries() (
  local esp_uuid=$1 efivars=$2 file
  local guid=8be4df61-93ca-11d2-aa0d-00e098032b8c
  local hex='[0-9A-Fa-f]'
  local boot_glob="Boot$hex$hex$hex$hex-$guid"
  [[ "$(findmnt -nro FSTYPE --target "$efivars")" == efivarfs && -r "$efivars" && -w "$efivars" ]] ||
    die "Writable UEFI firmware variables are required."
  cd -- "$efivars" || die "Cannot enter $efivars."
  LC_ALL=C efibootmgr -v || die "Cannot read UEFI boot entries."
  verbose "Replacing all firmware boot entries with the new Arch loader."
  if [[ -e BootNext-$guid ]]; then
    run efibootmgr -q -N
  fi
  # Enumerate the actual variables, including inactive entries outside BootOrder.
  shopt -s nullglob
  for file in $boot_glob; do
    run efibootmgr -q -b "${file:4:4}" -B
  done
  if [[ -e BootOrder-$guid ]]; then
    run efibootmgr -q -O
  fi
  if compgen -G "$boot_glob" >/dev/null || [[ -e BootNext-$guid || -e BootOrder-$guid ]]; then
    die "UEFI retained old boot entries or boot selections. Inspect efibootmgr -v from the live ISO."
  fi

  run bootctl --esp-path=/boot --variables=yes install
  # efibootmgr can omit an unreadable entry from its listing.
  # shellcheck disable=SC2206 # Expand the same filename pattern used for deletion.
  local registered=( $boot_glob )
  if ! LC_ALL=C efibootmgr -v | firmware_has_loader "$esp_uuid" "${#registered[@]}"; then
    die "Expected the active systemd-boot entry first, followed only by its optional fallback on the same ESP. Inspect efibootmgr -v before shutdown."
  fi
)
