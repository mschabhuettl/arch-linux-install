#!/bin/bash
# Sourced by the live installer and the target chroot for pc and nb.

require_secure_boot_setup() {
  local efivars=$1 guid=8be4df61-93ca-11d2-aa0d-00e098032b8c
  local setup secure
  if ! findmnt -rn -t efivarfs -O rw --mountpoint "$efivars" >/dev/null || [[ ! -w $efivars ]]; then
    die "Secure Boot setup requires writable efivarfs. Boot the Arch USB in UEFI mode."
  fi
  # The first four bytes in an efivarfs file are its attributes.
  setup=$(od -An -v -tu1 -j4 "$efivars/SetupMode-$guid") || die "Cannot read UEFI SetupMode."
  secure=$(od -An -v -tu1 -j4 "$efivars/SecureBoot-$guid") || die "Cannot read UEFI SecureBoot."
  if [[ ! $setup =~ ^[[:space:]]*1[[:space:]]*$ || ! $secure =~ ^[[:space:]]*0[[:space:]]*$ ]]; then
    die "Open the firmware Secure Boot menu, choose Clear All Secure Boot Keys (or Reset to Setup Mode if supported), save and boot the Arch USB. Expected SetupMode=1 and SecureBoot=0."
  fi
}

sign_secure_boot_files() {
  local esp=$1
  local loader=/usr/lib/systemd/boot/efi/systemd-bootx64.efi
  local cert=/var/lib/sbctl/keys/db/db.pem
  local fallback="$esp/EFI/systemd/systemd-boot-fallbackx64.efi" image kernel images=()
  # Sign the UKIs, never a bare /boot/vmlinuz-*: a signed bare kernel would
  # boot with any initramfs and command line placed next to it on the ESP.
  for kernel in "${UKI_KERNELS[@]}"; do
    images+=("$esp/$(uki_path "$kernel")")
  done
  images+=("$esp/EFI/systemd/systemd-bootx64.efi" "$esp/EFI/BOOT/BOOTX64.EFI")
  # bootctl may register its update fallback before it first creates the file.
  if [[ -e $fallback ]]; then
    images+=("$fallback")
  fi
  run sbctl sign -s -o "$loader.signed" "$loader"
  run sbverify --cert "$cert" "$loader.signed"
  for image in "${images[@]}"; do
    run sbctl sign -s "$image"
    run sbverify --cert "$cert" "$image"
  done
}

verify_enrolled_keys() {
  local keydir=${1:-/var/lib/sbctl/keys} enrolled role certificate
  enrolled=$(sbctl --json list-enrolled-keys) || die "Cannot read back the firmware keys. Inspect the enrollment before powering off."
  for role in PK KEK db; do
    certificate=$(openssl x509 -in "$keydir/$role/$role.pem" -outform DER | base64 -w0) ||
      die "Cannot read the local $role certificate."
    if ! jq -e --arg role "${role^^}" --arg cert "$certificate" 'any(.[$role][]?; .Raw == $cert)' <<< "$enrolled" >/dev/null; then
      die "Local $role certificate is missing from firmware. Keep the system mounted and inspect the enrollment."
    fi
  done
}

configure_secure_boot() (
  umask 077
  require_secure_boot_setup /sys/firmware/efi/efivars
  run sbctl create-keys
  sign_secure_boot_files "$1"
  run sbctl enroll-keys -m
  verify_enrolled_keys
  verbose "Verified boot image signatures and enrolled PK, KEK and db certificates."
)
