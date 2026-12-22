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

unmount_target() {
  local dir=${1:-/mnt} target
  verbose "Executing: umount -R $dir"
  if umount -R "$dir"; then
    return 0
  fi
  error_message "Still mounted below $dir:"
  error_message "$(findmnt -R -n -o TARGET,SOURCE "$dir" 2>&1)"
  if command -v fuser > /dev/null 2>&1; then
    while IFS= read -r target; do
      error_message "$(fuser -vm "$target" 2>&1)"
    done < <(findmnt -R -r -n -o TARGET "$dir")
  fi
  return 1
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    die "This script must be run as root."
  fi
}

# The installer erases disks and changes the keymap, the clock and the
# firmware boot entries of the machine it runs on. The initramfs of the Arch
# live ISO keeps the writable layer of its root file system in
# /run/archiso/cowspace, whether it started from a USB stick, was copied to
# RAM or came over the network. An installed system has no such directory.
require_live_iso() {
  local run=${1:-/run}
  if [[ ! -d "$run/archiso/cowspace" ]]; then
    die "This is not the Arch Linux live ISO. The installer only runs there. Nothing on this machine was changed."
  fi
}

# The live ISO fills pacman's keyring in pacman-init.service after its start.
# Until that has finished, pacman trusts no package signature and the first
# download fails. Wait for the service, at most the given number of seconds.
wait_for_live_keyring() {
  local limit=${1:-120} waited=0
  until systemctl is-active --quiet pacman-init.service; do
    if systemctl is-failed --quiet pacman-init.service; then
      die "pacman-init.service of the live ISO has failed, so pacman's keyring is not ready. See: systemctl status pacman-init.service"
    fi
    if (( waited >= limit )); then
      die "pacman-init.service of the live ISO is not active after $limit seconds, so pacman's keyring is not ready. See: systemctl status pacman-init.service"
    fi
    sleep 2
    waited=$((waited + 2))
  done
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

# Check every value of defaults.env and the host env that the installation
# uses, including those that only 01-post-chroot.sh reads. 00-pre-chroot.sh
# and preflight.sh call this before any disk is erased. Reports all problems
# and returns 1 if there is any.
# The users who get the personal setup: the Git identity prompt and Oh My
# Zsh. Their home and /etc files are one tree, home/users/mss and
# system/users/mss, to which the directories of nee are links.
personal_user() {
  [[ $USERNAME == mss || $USERNAME == nee ]]
}

validate_profile() {
  local rule var pattern min decl item result=0
  local -a items
  local pkg='^[a-z0-9@_+][a-z0-9@._+-]*$' locale='^[a-z]{2,3}_[A-Z]{2}\.UTF-8$'
  local size='^[1-9][0-9]*[MGT]$' url='^http://[^[:space:]]+$'
  # Single values with the pattern each must match.
  local -a values=(
    'HOSTNAME ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
    'USERNAME ^[a-z_][a-z0-9_-]{0,31}$'
    'USER_UID ^([1-9][0-9]*)?$'
    'VG_NAME ^[A-Za-z0-9_+.][A-Za-z0-9_+.-]*$'
    'TIMEZONE ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$'
    'KEYMAP ^[A-Za-z0-9_.-]+$'
    'X11_LAYOUT ^[A-Za-z0-9_.-]+$'
    'X11_VARIANT ^[A-Za-z0-9_.-]+$'
    "LOCALE_LANG $locale"
    "CACHE_SERVER $url"
    "PC_CACHE_SERVER $url"
    'REFLECTOR_COUNTRIES ^[A-Za-z ]+(,[A-Za-z ]+)*$'
    'SANITIZE_TIMEOUT ^[1-9][0-9]*$'
    "SWAP_SIZE $size"
    "ROOT_SIZE $size"
    "HOME_MIN_SIZE $size"
    'UCODE ^(amd|intel)$'
    'GPU ^(nvidia|amdgpu|intel)$'
    'TIMESYNC ^(timesyncd|chrony)$'
    'POWER ^(ppd|tlp|tuned)$'
    'GAMING ^[01]$'
    'SECURE_BOOT ^[01]$'
    'PLYMOUTH ^[01]$'
    'HOME_CACHE ^(static|lan|transfer)$'
    'CMDLINE_EXTRA ^[^[:cntrl:]]*$'
  )
  # Arrays with the pattern of their items and the least number of items.
  local -a lists=(
    "GEN_LOCALES $locale 1"
    "PACSTRAP_PKGS $pkg 1"
    "COMMON_PKGS $pkg 1"
    "GAMING_PKGS $pkg 0"
    "EXTRA_PKGS $pkg 0"
    "AUR_PKGS $pkg 0"
    'EXTRA_GROUPS ^[a-z_][a-z0-9_-]*$ 0'
    'MODULES_EXTRA ^[A-Za-z0-9_-]+$ 0'
  )
  for rule in "${values[@]}"; do
    var=${rule%% *} pattern=${rule#* }
    if ! decl=$(declare -p "$var" 2> /dev/null); then
      error_message "$var is not set."
      result=1
    elif [[ $decl =~ ^declare\ -[a-zA-Z]*[aA] ]]; then
      error_message "$var must be a single value, not an array."
      result=1
    elif [[ ! ${!var} =~ $pattern ]]; then
      error_message "Invalid $var '${!var}' (expected $pattern)."
      result=1
    fi
  done
  for rule in "${lists[@]}"; do
    read -r var pattern min <<< "$rule"
    if ! decl=$(declare -p "$var" 2> /dev/null); then
      error_message "$var is not set."
      result=1
      continue
    elif [[ ! $decl =~ ^declare\ -[a-zA-Z]*a ]]; then
      error_message "$var must be an array."
      result=1
      continue
    fi
    local -n list=$var
    items=("${list[@]}")
    unset -n list
    if (( ${#items[@]} < min )); then
      error_message "$var must not be empty."
      result=1
    fi
    for item in "${items[@]}"; do
      if [[ ! $item =~ $pattern ]]; then
        error_message "Invalid item '$item' in $var (expected $pattern)."
        result=1
      fi
    done
  done
  (( result == 0 )) || return 1
  if [[ $USERNAME == root ]]; then
    error_message "USERNAME must not be root."
    result=1
  fi
  # locale-gen only creates the locales of GEN_LOCALES.
  if [[ " ${GEN_LOCALES[*]} " != *" $LOCALE_LANG "* ]]; then
    error_message "LOCALE_LANG '$LOCALE_LANG' is not in GEN_LOCALES."
    result=1
  fi
  # 01-post-chroot.sh selects this theme, which only the AUR has.
  if [[ $PLYMOUTH == 1 && " ${AUR_PKGS[*]} " != *" plymouth-theme-arch-os "* ]]; then
    error_message "PLYMOUTH=1 needs plymouth-theme-arch-os in AUR_PKGS."
    result=1
  fi
  if [[ -d /usr/share/zoneinfo && ! -f /usr/share/zoneinfo/$TIMEZONE ]]; then
    error_message "Unknown TIMEZONE '$TIMEZONE' (no such file in /usr/share/zoneinfo)."
    result=1
  fi
  return "$result"
}

# Translate the switches of the host env into packages, initramfs hooks and
# modules and kernel options, and collect the packages of both installation
# steps.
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

  # mkinitcpio hooks. keyboard comes before autodetect, so the image holds
  # all keyboard drivers and not only those of the keyboard that is connected
  # during installation. The passphrase prompt needs whichever is there later.
  HOST_HOOKS=(base systemd keyboard)
  if [[ "$PLYMOUTH" == 1 ]]; then
    HOST_HOOKS+=(plymouth)
  fi
  HOST_HOOKS+=(autodetect microcode modconf)
  if [[ "$USE_KMS_HOOK" -eq 1 ]]; then
    HOST_HOOKS+=(kms)
  fi
  HOST_HOOKS+=(sd-vconsole block sd-encrypt lvm2 filesystems fsck)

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
  if [[ "$HOME_CACHE" != static ]]; then
    # verify-nas-host-key, which checks the NAS for the cache selection.
    HOST_CHROOT_PKGS+=(python-paramiko)
  fi
}

# arch-chroot -S runs the chroot as a systemd service with a private /tmp
# that only root can write (mode 0755) and that holds 10% of the RAM. The new
# user builds yay and the AUR packages there, so give it the mode and the
# size of a regular /tmp. A /tmp that already has that mode, as in a chroot
# without -S, stays as it is.
prepare_chroot_tmp() {
  local tmp=${1:-/tmp}
  [[ $(stat -c %a "$tmp") != 1777 ]] || return 0
  run chmod 1777 "$tmp"
  if [[ $(findmnt -nro FSTYPE --mountpoint "$tmp") == tmpfs ]]; then
    run mount -o remount,size=50% "$tmp"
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

# Print a blkid tag of a device, such as its UUID. blkid returns 2 without
# any message when the device has no such tag, and `set -e` would then stop
# the installer silently.
device_tag() {
  local tag=$1 device=$2 value
  value=$(blkid -s "$tag" -o value "$device") || true
  # The caller captures the output, so the message goes to stderr.
  [[ -n "$value" ]] || die "Cannot read the $tag of $device." >&2
  echo "$value"
}

# 00-pre-chroot.sh enters the new system with arch-chroot -S, which older
# versions of arch-install-scripts do not have. Without this check the
# installation would stop there, after the disks are erased.
require_arch_chroot_systemd_run() {
  grep -q '^ *-S ' <<< "$(arch-chroot -h 2>&1)" ||
    die "arch-chroot on this live system has no -S option. Boot a current Arch Linux ISO."
}

# Print the commands that release what an interrupted installation of the
# given host left open on the live ISO. A new run refuses the disks until
# then.
cleanup_commands() {
  printf '%s\n' "swapoff /dev/$VG_NAME/swap" 'umount -R /mnt'
  if [[ $1 == pc ]]; then
    echo 'cryptsetup close cryptgames'
  fi
  printf '%s\n' "vgchange -an $VG_NAME" 'cryptsetup close cryptlvm'
}

# If the home cache does not answer, pacman waits for its connection timeout
# on every single package before it turns to the mirrors. Ask the cache once,
# and stop the installation if it stays silent.
add_cache_server_if_reachable() {
  local server
  [[ $CACHE_SERVER =~ ^http://[^/]+ ]] || die "Unexpected CACHE_SERVER '$CACHE_SERVER'."
  server=${BASH_REMATCH[0]}
  # Any HTTP answer will do, also an error status.
  if curl -s -o /dev/null --connect-timeout 3 --max-time 5 "$server/"; then
    add_cache_server "$@"
  else
    die "The package cache $server does not answer."
  fi
}

# Minimum layout: root, swap, home and 1344 MiB for the ESP, LVM reserve
# and GPT/LUKS/LVM metadata. The caller requires a disk larger than this.
min_system_bytes() {
  local root_bytes swap_bytes home_bytes
  root_bytes=$(numfmt --from=iec "$1") || return 1
  [[ $root_bytes =~ ^[1-9][0-9]*$ ]] || return 1
  swap_bytes=$(numfmt --from=iec "$2") || return 1
  [[ $swap_bytes =~ ^[1-9][0-9]*$ ]] || return 1
  home_bytes=$(numfmt --from=iec "$3") || return 1
  [[ $home_bytes =~ ^[1-9][0-9]*$ ]] || return 1
  echo $(( root_bytes + swap_bytes + home_bytes + 1344*1024*1024 ))
}

# A function of its own so that tests can stand in for the device node.
is_block_device() {
  [[ -b $1 ]]
}

check_install_disk() {
  local disk=$1
  if [[ ! "$disk" =~ ^/dev/nvme[0-9]+n[0-9]+$ ]] || ! is_block_device "$disk"; then
    die "Select a whole NVMe namespace."
  fi
  # Refuse mounted filesystems, swap, read-only media and active device-mapper
  # holders. A wiped namespace can have no partition nodes yet.
  if ! lsblk --json --tree -o NAME,TYPE,RO,MOUNTPOINTS "$disk" |
    jq -e '[.. | objects | select(has("type"))] |
      length > 0 and all(.[]; (.type == "disk" or .type == "part") and
      (.ro == false or .ro == 0) and all(.mountpoints[]?; . == null))' >/dev/null; then
    die "Disk $disk is busy, read-only or could not be inspected."
  fi
}

# After opening the installer's mappings, only recheck the disk identity.
check_confirmed_disk() {
  local disk=$1 expected_seq=$2
  if [[ ${3:-} != identity-only ]]; then
    check_install_disk "$disk"
  fi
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
  # Keep bare kernels readable only by root, even after package updates.
  install -d -m 700 "$root/usr/lib/kernel-copy"
  # mkinitcpio would otherwise embed /proc/cmdline, here that of the live ISO.
  printf '%s\n' "$cmdline" > "$root/etc/kernel/cmdline"
  for kernel in "${UKI_KERNELS[@]}"; do
    cat > "$root/etc/mkinitcpio.d/$kernel.preset" <<EOF
# mkinitcpio preset for the '$kernel' package, written by the installer.
# The UKI embeds the command line from /etc/kernel/cmdline. pacman copies the
# bare kernel to ALL_kver. That is not on the ESP: if writing a UKI fails,
# sbctl signs the bare kernel instead, and a signed bare kernel on the ESP
# would start with any initramfs and command line.
ALL_kver="/usr/lib/kernel-copy/vmlinuz-$kernel"
PRESETS=('default')
default_uki="/boot/$(uki_path "$kernel")"
EOF
  done
  first=$(uki_path "${UKI_KERNELS[0]}")
  cat > "$esp/loader/loader.conf" <<EOF
default  ${first##*/}
timeout  1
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

# Print the active loader IDs on this ESP, primary first, or verify the final
# listing when the number of firmware variables is supplied.
firmware_loader_ids() {
  LC_ALL=C awk -v uuid="$1" -v registered="${2:-}" '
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
        primary = primary == "" ? id : primary "," id
      else if (path == "\\efi\\systemd\\systemd-boot-fallbackx64.efi")
        fallback = fallback == "" ? id : fallback "," id
    }
    END {
      expected = primary
      if (fallback != "") expected = primary "," fallback
      if (registered == "") {
        if (primary == "") exit 1
        print expected
        exit
      }
      exit !(primary != "" && count == registered &&
             count == (fallback == "" ? 1 : 2) && order == expected)
    }
  '
}

firmware_has_loader() {
  firmware_loader_ids "$1" "$2"
}

register_firmware_loader() (
  local esp_uuid=$1 efivars=$2 ids_file=$3 ids
  [[ "$(findmnt -nro FSTYPE --target "$efivars")" == efivarfs && -r "$efivars" && -w "$efivars" ]] ||
    die "Writable UEFI firmware variables are required."
  cd -- "$efivars" || die "Cannot enter $efivars."
  LC_ALL=C efibootmgr -v || die "Cannot read UEFI boot entries."
  run bootctl --esp-path=/boot --variables=yes install
  if ! ids=$(LC_ALL=C efibootmgr -v | firmware_loader_ids "$esp_uuid"); then
    die "Expected an active systemd-boot entry on the selected ESP. Inspect efibootmgr -v before shutdown."
  fi
  printf '%s\n' "$ids" > "$ids_file" || die "Cannot record the registered loader IDs."
)

remove_other_firmware_entries() (
  local esp_uuid=$1 efivars=$2 ids_file=$3 file id keep listing current
  local guid=8be4df61-93ca-11d2-aa0d-00e098032b8c
  local hex='[0-9A-Fa-f]'
  local boot_glob="Boot$hex$hex$hex$hex-$guid"
  keep=$(cat "$ids_file" 2>/dev/null) || die "Cannot read the registered loader IDs."
  [[ $keep =~ ^[[:xdigit:]]{4}(,[[:xdigit:]]{4})*$ ]] || die "Invalid registered loader IDs."
  keep=${keep,,}
  cd -- "$efivars" || die "Cannot enter $efivars."
  listing=$(LC_ALL=C efibootmgr -v) || die "Cannot read UEFI boot entries."
  current=$(firmware_loader_ids "$esp_uuid" <<< "$listing") && [[ $current == "$keep" ]] ||
    die "Registered loader entries changed. Inspect efibootmgr -v before shutdown."
  verbose "Removing other firmware boot entries."
  # Verify the new boot selections before deleting any old entry.
  run efibootmgr -q -o "$keep"
  if [[ -e BootNext-$guid ]]; then
    run efibootmgr -q -N
  fi
  [[ ! -e BootNext-$guid ]] ||
    die "UEFI retained old boot entries or boot selections. Inspect efibootmgr -v from the live ISO."
  listing=$(LC_ALL=C efibootmgr -v) || die "Cannot read UEFI boot entries."
  [[ $(awk '/^BootOrder:/ { print tolower($2) }' <<< "$listing") == "$keep" ]] ||
    die "UEFI did not retain the registered loader BootOrder. Inspect efibootmgr -v before shutdown."
  # Enumerate the actual variables, including inactive entries outside BootOrder.
  shopt -s nullglob
  for file in $boot_glob; do
    id=${file:4:4}
    [[ ,$keep, != *,${id,,},* ]] || continue
    run efibootmgr -q -b "${file:4:4}" -B
  done
  for file in $boot_glob; do
    id=${file:4:4}
    [[ ,$keep, == *,${id,,},* ]] ||
      die "UEFI retained old boot entries or boot selections. Inspect efibootmgr -v from the live ISO."
  done
  [[ ! -e BootNext-$guid ]] ||
    die "UEFI retained old boot entries or boot selections. Inspect efibootmgr -v from the live ISO."
  # efibootmgr can omit an unreadable entry from its listing.
  # shellcheck disable=SC2206 # Expand the same filename pattern used for deletion.
  local registered=( $boot_glob )
  listing=$(LC_ALL=C efibootmgr -v) || die "Cannot read UEFI boot entries."
  current=$(firmware_loader_ids "$esp_uuid" <<< "$listing") && [[ $current == "$keep" ]] ||
    die "Registered loader entries changed. Inspect efibootmgr -v before shutdown."
  if ! firmware_has_loader "$esp_uuid" "${#registered[@]}" <<< "$listing"; then
    die "Expected the active systemd-boot entry first, followed only by its optional fallback on the same ESP. Inspect efibootmgr -v before shutdown."
  fi
)
