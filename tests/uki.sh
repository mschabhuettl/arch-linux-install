#!/bin/bash
set -euo pipefail
# Check the files configure_uki writes for mkinitcpio and systemd-boot.

source "$(dirname "$0")/../common/lib.sh"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
esp="$root/boot"
cmdline='rd.luks.name=1234=cryptlvm root=/dev/vg/root quiet'

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

configure_uki "$root" "$esp" "$cmdline"
# A second run, as after a retry, must leave the same files.
configure_uki "$root" "$esp" "$cmdline"

[[ $(<"$root/etc/kernel/cmdline") == "$cmdline" ]] || fail 'unexpected kernel command line file'
[[ -d $esp/EFI/Linux ]] || fail 'missing UKI directory on the ESP'

# Read the preset the way mkinitcpio and its pacman hook do: by sourcing it.
# The preset assigns ALL_kver and default_uki.
# shellcheck disable=SC2154
(
  # shellcheck source=/dev/null
  source "$root/etc/mkinitcpio.d/linux.preset"
  [[ ${PRESETS[*]} == default ]] || fail "unexpected presets: ${PRESETS[*]}"
  [[ $ALL_kver == /boot/vmlinuz-linux ]] || fail "unexpected kernel: $ALL_kver"
  [[ $default_uki == /boot/$UKI_PATH ]] || fail "unexpected UKI path: $default_uki"
  # A separate initramfs would sit next to the kernel without a signature.
  [[ ! -v default_image && ! -v ALL_image ]] || fail 'the preset still builds a separate initramfs'
)

# systemd-boot uses the UKI file name as the entry id of a type #2 entry.
expected="default  arch-linux.efi
timeout  0
console-mode max
editor   no"
[[ $(<"$esp/loader/loader.conf") == "$expected" ]] || fail 'unexpected loader.conf'
