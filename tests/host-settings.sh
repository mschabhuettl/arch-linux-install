#!/bin/bash
set -euo pipefail
# Check what resolve_host_settings derives from each host env: the package
# lists of both installation steps, the AUR packages, the GPU settings and
# the mkinitcpio hooks.

repo="$(cd "$(dirname "$0")/.." && pwd)"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
# shellcheck source=lib/blocks.sh
source "$(dirname "$0")/lib/blocks.sh"

# settings HOST prints the resolved settings of a host, one "name: values"
# line each. A subshell keeps the hosts apart.
settings() (
  HOST=$1
  # shellcheck source=../common/lib.sh
  source "$repo/common/lib.sh"
  # shellcheck source=../common/defaults.env
  source "$repo/common/defaults.env"
  # shellcheck source=/dev/null
  source "$repo/hosts/$HOST.env"
  # Values a test wants to try in place of those of the host env.
  eval "${2:-}"
  resolve_host_settings
  # shellcheck disable=SC2154 # resolve_host_settings assigns these.
  printf '%s\n' "pacstrap: ${HOST_PACSTRAP_PKGS[*]}" "chroot: ${HOST_CHROOT_PKGS[*]}" \
    "aur: ${AUR_PKGS[*]}" "modules: ${GPU_MODULES[*]}" "cmdline: $GPU_CMDLINE" "kms: $USE_KMS_HOOK" \
    "hooks: ${HOST_HOOKS[*]}" \
    "switches: SECURE_BOOT=$SECURE_BOOT PLYMOUTH=$PLYMOUTH HOME_CACHE=$HOME_CACHE EXTRA_GROUPS=(${EXTRA_GROUPS[*]})"
)

# has HOST NAME PACKAGE... and lacks HOST NAME PACKAGE... check one list.
has() {
  local host=$1 name=$2 line pkg
  shift 2
  line=$(settings "$host" | grep "^$name: ") || fail "$host: no $name line"
  for pkg in "$@"; do
    [[ " ${line#*: } " == *" $pkg "* ]] || fail "$host: $name lacks $pkg"
  done
}

lacks() {
  local host=$1 name=$2 line pkg
  shift 2
  line=$(settings "$host" | grep "^$name: ") || fail "$host: no $name line"
  for pkg in "$@"; do
    [[ " ${line#*: } " != *" $pkg "* ]] || fail "$host: $name has $pkg"
  done
}

line() {
  settings "$1" | grep "^$2: "
}

# The desktop: NVIDIA with DKMS for both kernels, Tuned, gaming, all AUR packages.
has pc pacstrap base linux amd-ucode acl zsh-autosuggestions
lacks pc pacstrap intel-ucode
has pc chroot linux-lts fwupd nvidia-open-dkms tuned linux-headers linux-lts-headers \
  virtualbox-host-dkms lib32-nvidia-utils gamescope lib32-gamemode pkgfile
lacks pc chroot mesa tlp chrony power-profiles-daemon
has pc aur plymouth-theme-arch-os zsh-theme-powerlevel10k-git virtio-win ttf-ms-win11-auto
[[ $(line pc modules) == 'modules: nvidia nvidia_modeset nvidia_uvm nvidia_drm' ]] || fail 'pc: unexpected GPU modules'
[[ $(line pc cmdline) == 'cmdline: nvidia_drm.modeset=1 nvidia_drm.fbdev=1' ]] || fail 'pc: unexpected GPU command line'
[[ $(line pc kms) == 'kms: 0' ]] || fail 'pc: the kms hook must stay off with NVIDIA'

# The notebook: Mesa, TLP, chrony, gaming, the AUR packages without virtio-win.
has nb pacstrap base linux amd-ucode
lacks nb pacstrap acl
has nb chroot linux-lts mesa tlp chrony lib32-mesa gamescope pkgfile
lacks nb chroot nvidia-open-dkms tuned dkms linux-lts-headers
has nb aur plymouth-theme-arch-os zsh-theme-powerlevel10k-git ttf-ms-win11-auto
lacks nb aur virtio-win
[[ $(line nb modules) == 'modules: amdgpu' && $(line nb kms) == 'kms: 1' ]] || fail 'nb: unexpected GPU settings'
[[ $(line nb cmdline) == 'cmdline: ' ]] || fail "nb: unexpected GPU command line: $(line nb cmdline)"

# NB-Nicola: the packages of the notebook above with the drivers of an Intel
# GPU and the firmware for its sound.
has nb-nee pacstrap base linux intel-ucode
lacks nb-nee pacstrap amd-ucode acl
has nb-nee chroot linux-lts mesa tlp chrony lib32-mesa vulkan-intel lib32-vulkan-intel sof-firmware gamescope pkgfile
lacks nb-nee chroot vulkan-radeon lib32-vulkan-radeon nvidia-open-dkms tuned dkms linux-lts-headers kde-network-meta
has nb-nee aur ttf-ms-win11-auto
[[ $(line nb-nee aur) == "$(line nb aur)" ]] || fail "nb-nee: other AUR packages than nb: $(line nb-nee aur)"
[[ $(line nb-nee modules) == 'modules: i915' && $(line nb-nee kms) == 'kms: 1' ]] || fail 'nb-nee: unexpected GPU settings'
[[ $(line nb-nee cmdline) == 'cmdline: ' ]] || fail "nb-nee: unexpected GPU command line: $(line nb-nee cmdline)"
# Apart from the GPU drivers and the sound firmware it installs what nb does.
without() {
  local line=" $1 " pkg
  shift
  for pkg in "$@"; do line=${line// $pkg / }; done
  echo "$line"
}
[[ $(without "$(line nb-nee chroot)" vulkan-intel lib32-vulkan-intel sof-firmware) == \
  "$(without "$(line nb chroot)" vulkan-radeon lib32-vulkan-radeon)" ]] ||
  fail 'nb-nee: the packages differ from nb in more than the GPU drivers and sof-firmware'
[[ $(without "$(line nb-nee pacstrap)" intel-ucode) == "$(without "$(line nb pacstrap)" amd-ucode)" ]] ||
  fail 'nb-nee: the pacstrap packages differ from nb in more than the microcode'

# Values that no host uses: no gaming, no personal packages and nothing from
# the AUR, here with Intel.
(
  source "$repo/common/defaults.env"
  [[ " ${MATTHIAS_PKGS[*]} " != *' jq '* ]] || fail 'jq is still in the personal package list'
)
plain='UCODE=intel; GPU=intel; GAMING=0; PLYMOUTH=0; EXTRA_PKGS=(sof-firmware); AUR_PKGS=()'
plain_line() {
  settings nb "$plain" | grep "^$1: "
}
[[ " $(plain_line pacstrap) " == *' intel-ucode '* && " $(plain_line pacstrap) " != *' amd-ucode '* ]] ||
  fail 'UCODE=intel does not select intel-ucode alone'
for pkg in linux-lts mesa tlp chrony sof-firmware jq; do
  [[ " $(plain_line chroot) " == *" $pkg "* ]] || fail "the plain host lacks $pkg"
done
for pkg in gamescope lib32-gamemode pkgfile nmap; do
  [[ " $(plain_line chroot) " != *" $pkg "* ]] || fail "the plain host has $pkg"
done
[[ $(plain_line aur) == 'aur: ' ]] || fail 'the plain host has AUR packages'
[[ $(plain_line modules) == 'modules: i915' && $(plain_line kms) == 'kms: 1' ]] || fail 'GPU=intel: unexpected GPU settings'
[[ $(plain_line cmdline) == 'cmdline: ' ]] || fail "GPU=intel: unexpected GPU command line: $(plain_line cmdline)"

# What each host switches on. The notebooks select the home cache by network,
# the desktop also uses its transfer VLAN. The cache selection checks the NAS
# with python-paramiko.
[[ $(line pc switches) == 'switches: SECURE_BOOT=1 PLYMOUTH=1 HOME_CACHE=transfer EXTRA_GROUPS=(uucp)' ]] ||
  fail "pc: unexpected switches: $(line pc switches)"
[[ $(line nb switches) == 'switches: SECURE_BOOT=1 PLYMOUTH=1 HOME_CACHE=lan EXTRA_GROUPS=(uucp)' ]] ||
  fail "nb: unexpected switches: $(line nb switches)"
[[ $(line nb-nee switches) == "$(line nb switches)" ]] ||
  fail "nb-nee: unexpected switches: $(line nb-nee switches)"
for host in pc nb nb-nee; do
  has "$host" chroot python-paramiko
  [[ $(settings "$host" 'HOME_CACHE=static' | grep '^chroot: ') != *' python-paramiko '* ]] ||
    fail "$host: HOME_CACHE=static selects python-paramiko"
done

# The mkinitcpio hooks. keyboard stands before autodetect, which keeps the
# drivers of all keyboards in the image, and sd-encrypt unlocks the root volume
# before lvm2 finds it. PLYMOUTH=1 adds Plymouth, NVIDIA leaves kms out.
[[ $(line pc hooks) == 'hooks: base systemd keyboard plymouth autodetect microcode modconf sd-vconsole block sd-encrypt lvm2 filesystems fsck' ]] ||
  fail "pc: unexpected hooks: $(line pc hooks)"
[[ $(line nb hooks) == 'hooks: base systemd keyboard plymouth autodetect microcode modconf kms sd-vconsole block sd-encrypt lvm2 filesystems fsck' ]] ||
  fail "nb: unexpected hooks: $(line nb hooks)"
[[ $(line nb-nee hooks) == "$(line nb hooks)" ]] || fail "nb-nee: unexpected hooks: $(line nb-nee hooks)"
[[ $(plain_line hooks) == 'hooks: base systemd keyboard autodetect microcode modconf kms sd-vconsole block sd-encrypt lvm2 filesystems fsck' ]] ||
  fail "PLYMOUTH=0 keeps the plymouth hook: $(plain_line hooks)"
# The chroot part writes exactly these hooks.
# shellcheck disable=SC2016 # The line as it stands in the script.
hooks=$(grep -n -Fx 'HOOKS=(${HOST_HOOKS[*]})' "$repo/common/01-post-chroot.sh" | cut -d: -f1) || true
[[ $hooks =~ ^[0-9]+$ ]] || fail '01-post-chroot.sh does not write the resolved hooks'
[[ $(sed -n "$((hooks - 1))p" "$repo/common/01-post-chroot.sh") == 'cat > /etc/mkinitcpio.conf.d/90-install.conf <<EOF' ]] ||
  fail '01-post-chroot.sh does not write the resolved hooks to 90-install.conf'
top_level "$repo/common/01-post-chroot.sh" "$((hooks - 1))" 'the mkinitcpio configuration'

# The other values of the switches.
[[ $(settings nb 'POWER=ppd; TIMESYNC=timesyncd' | grep '^chroot: ') == *' power-profiles-daemon '* ]] ||
  fail 'ppd does not select power-profiles-daemon'
[[ $(settings nb 'POWER=ppd; TIMESYNC=timesyncd' | grep '^chroot: ') != *' chrony '* ]] ||
  fail 'timesyncd selects chrony'
[[ $(settings nb 'GAMING=0' | grep '^chroot: ') != *' gamescope '* ]] || fail 'GAMING=0 selects the gaming packages'

# An unknown value stops before anything else happens.
for change in 'UCODE=arm' 'GPU=matrox' 'POWER=solar' 'TIMESYNC=sundial'; do
  if output=$(settings pc "$change" 2>&1); then
    fail "$change was accepted"
  fi
  [[ $output == *"Unknown ${change%%=*} '${change#*=}'"* ]] || fail "$change: unexpected message: $output"
done
