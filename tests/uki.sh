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
[[ -d $root/usr/lib/kernel-copy && $(stat -c %a "$root/usr/lib/kernel-copy") == 700 ]] ||
  fail 'the kernel-copy directory is not private (mode 700)'
# A second run, as after a retry, must leave the same files.
configure_uki "$root" "$esp" "$cmdline"

[[ $(<"$root/etc/kernel/cmdline") == "$cmdline" ]] || fail 'unexpected kernel command line file'
[[ -d $esp/EFI/Linux ]] || fail 'missing UKI directory on the ESP'
[[ ${UKI_KERNELS[*]} == 'linux linux-lts' ]] || fail "unexpected kernels: ${UKI_KERNELS[*]}"
preset_files=("$root"/etc/mkinitcpio.d/*.preset)
[[ ${#preset_files[@]} == 2 ]] || fail "unexpected preset files: ${preset_files[*]}"

# Read each preset the way mkinitcpio and its pacman hook do: by sourcing it.
# The preset assigns ALL_kver and default_uki.
for kernel in linux linux-lts; do
  # shellcheck disable=SC2154
  (
    # shellcheck source=/dev/null
    source "$root/etc/mkinitcpio.d/$kernel.preset"
    [[ ${PRESETS[*]} == default ]] || fail "$kernel: unexpected presets: ${PRESETS[*]}"
    [[ $ALL_kver == "/usr/lib/kernel-copy/vmlinuz-$kernel" ]] || fail "$kernel: unexpected kernel: $ALL_kver"
    [[ $default_uki == "/boot/EFI/Linux/arch-$kernel.efi" ]] ||
      fail "$kernel: unexpected UKI path: $default_uki"
    # A separate initramfs would sit next to the kernel without a signature.
    [[ ! -v default_image && ! -v ALL_image ]] || fail "$kernel: the preset builds a separate initramfs"
  )
done

# systemd-boot uses the UKI file name as the entry id of a type #2 entry and
# boots the regular kernel. The menu stays for one second, which is enough to
# select linux-lts when the regular kernel does not boot.
expected="default  arch-linux.efi
timeout  1
console-mode max
editor   no"
[[ $(<"$esp/loader/loader.conf") == "$expected" ]] || fail 'unexpected loader.conf'
