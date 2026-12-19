#!/bin/bash
set -euo pipefail
# Check what resolve_host_settings derives from each host env: the package
# lists of both installation steps, the AUR packages and the GPU settings.

repo="$(cd "$(dirname "$0")/.." && pwd)"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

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
    "aur: ${AUR_PKGS[*]}" "modules: ${GPU_MODULES[*]}" "cmdline: $GPU_CMDLINE" "kms: $USE_KMS_HOOK"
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
has pc aur plymouth-theme-arch-os zsh-theme-powerlevel10k-git virtio-win
[[ $(line pc modules) == 'modules: nvidia nvidia_modeset nvidia_uvm nvidia_drm' ]] || fail 'pc: unexpected GPU modules'
[[ $(line pc cmdline) == 'cmdline: nvidia_drm.modeset=1 nvidia_drm.fbdev=1' ]] || fail 'pc: unexpected GPU command line'
[[ $(line pc kms) == 'kms: 0' ]] || fail 'pc: the kms hook must stay off with NVIDIA'

# The notebook: Mesa, TLP, chrony, gaming, the AUR packages without virtio-win.
has nb pacstrap base linux amd-ucode
lacks nb pacstrap acl
has nb chroot linux-lts mesa tlp chrony lib32-mesa gamescope pkgfile
lacks nb chroot nvidia-open-dkms tuned dkms linux-lts-headers
has nb aur plymouth-theme-arch-os zsh-theme-powerlevel10k-git
lacks nb aur virtio-win
[[ $(line nb modules) == 'modules: amdgpu' && $(line nb kms) == 'kms: 1' ]] || fail 'nb: unexpected GPU settings'

# NB-Nicola: Intel, no gaming, no personal packages and nothing from the AUR.
has nb-nee pacstrap base linux intel-ucode
has nb-nee chroot linux-lts mesa tlp chrony sof-firmware kde-network-meta
lacks nb-nee chroot gamescope lib32-gamemode pkgfile nmap
[[ $(line nb-nee aur) == 'aur: ' ]] || fail 'nb-nee: unexpected AUR packages'
[[ $(line nb-nee modules) == 'modules: i915' && $(line nb-nee kms) == 'kms: 1' ]] || fail 'nb-nee: unexpected GPU settings'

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
