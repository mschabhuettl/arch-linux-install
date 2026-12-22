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

# efivarfs stores four attribute bytes before the revocation list itself.
dbx_is_empty() {
  local dbx="$1/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
  [[ ! -e $dbx || $(stat -c %s "$dbx") -le 4 ]]
}

prepare_dbx_update() {
  # fwupd is not on the live ISO. Fetching it and the LVFS metadata before
  # any disk is erased leaves one small download for the end.
  run pacman -S --needed --noconfirm fwupd
  local status=0
  verbose "Executing: fwupdtool refresh"
  fwupdtool refresh || status=$?
  # Status 2 is fwupdtool's documented "nothing to do" status, returned on
  # a second installer run in the same live session. Every status other than
  # 0 or 2 stops the installation.
  [[ $status == 0 || $status == 2 ]] || die "Command failed -> fwupdtool refresh (status $status)"
}

update_dbx() {
  local efivars=$1 devices id status=0
  local help="The installed system is complete and boots without it. Fill the list later on the running system: fwupdmgr refresh && fwupdmgr update"
  devices=$(fwupdtool get-devices --json --plugins uefi-dbx < /dev/null) ||
    die "Cannot read the UEFI dbx device. $help"
  id=$(jq -r '[.Devices[]? | select(.Plugin == "uefi_dbx") | .DeviceId] | join(" ")' <<< "$devices") ||
    die "Cannot read the UEFI dbx device id. $help"
  [[ $id =~ ^[0-9a-f]{40}$ ]] || die "fwupd found no UEFI dbx device. $help"
  # With stdin from /dev/null fwupd does not prompt even on a terminal.
  # Its safety checks stay on: do not use --force for the update.
  verbose "Executing: fwupdtool update $id -y --no-reboot-check"
  if ! fwupdtool update "$id" -y --no-reboot-check < /dev/null; then
    die "Cannot update the firmware's revocation list (dbx). $help"
  fi
  # The update can return 0 after a write failure; check that no update remains.
  fwupdtool get-updates "$id" < /dev/null > /dev/null || status=$?
  case "$status" in
    2) ;;
    0) die "fwupd still offers a UEFI dbx update, so the update was not installed. $help" ;;
    *) die "Cannot check the UEFI dbx update (status $status). $help" ;;
  esac
  if dbx_is_empty "$efivars"; then
    die "The firmware's revocation list (dbx) is still empty. $help"
  fi
}

sign_secure_boot_files() {
  local esp=$1
  local loader=/usr/lib/systemd/boot/efi/systemd-bootx64.efi
  local fwupd=/usr/lib/fwupd/efi/fwupdx64.efi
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
  # With Secure Boot on, fwupd only starts the signed copy of its UEFI capsule
  # loader. sbctl signs it again after fwupd-efi updates.
  run sbctl sign -s -o "$fwupd.signed" "$fwupd"
  run sbverify --cert "$cert" "$fwupd.signed"
  for image in "${images[@]}"; do
    run sbctl sign -s "$image"
    run sbverify --cert "$cert" "$image"
  done
}

# fwupd would start its signed capsule loader through shim. These systems boot
# without shim, and the firmware trusts the own db key directly.
disable_fwupd_shim() {
  local conf=$1 tmp
  [[ -e $conf ]] || install -D -m 640 /dev/null "$conf" || return 1
  tmp=$(mktemp "$conf.XXXXXX") || return 1
  if ! awk '
    /^[[:blank:]]*\[/ {
      section = /^[[:blank:]]*\[uefi_capsule\][[:blank:]]*$/
      print
      if (section && !done) { print "DisableShimForSecureBoot=true"; done = 1 }
      next
    }
    section && /^[[:blank:]]*DisableShimForSecureBoot[[:blank:]]*=/ { next }
    { print }
    END {
      if (done) exit
      if (NR) print ""
      print "[uefi_capsule]"
      print "DisableShimForSecureBoot=true"
    }
  ' "$conf" > "$tmp" || ! chmod --reference="$conf" "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  mv -f -- "$tmp" "$conf"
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
  disable_fwupd_shim /etc/fwupd/fwupd.conf || die "Cannot configure fwupd for Secure Boot."
  run sbctl enroll-keys -m
  verify_enrolled_keys
  verbose "Verified boot image signatures and enrolled PK, KEK and db certificates."
)
