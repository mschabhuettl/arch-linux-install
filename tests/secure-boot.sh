#!/bin/bash
# Stubs replace commands and helpers that the tested functions call.
# shellcheck disable=SC2329
set -euo pipefail

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
# shellcheck source=../common/secure-boot.sh
source "$common/secure-boot.sh"

fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
efivars="$fixture/efivars"
keys="$fixture/keys"
esp="$fixture/esp"
mkdir -p "$efivars" "$keys" "$esp/EFI/systemd"
guid=8be4df61-93ca-11d2-aa0d-00e098032b8c

# Test each helper in a new shell context because die exits its caller.
reject() {
  local result
  set +e
  (set -e; "$@") >/dev/null 2>&1
  result=$?
  set -e
  if (( result == 0 )); then
    printf 'Unexpected success: %s\n' "$*" >&2
    exit 1
  fi
}

efi_byte() {
  # efivarfs exposes a little-endian 4-byte attributes header before the value.
  printf '\x07\x00\x00\x00%b' "$2" > "$efivars/$1-$guid"
}

findmnt() { [[ $* == *"-t efivarfs -O rw"* ]]; }

efi_byte SetupMode '\x01'
efi_byte SecureBoot '\x00'
require_secure_boot_setup "$efivars"
efi_byte SetupMode '\x00'
reject require_secure_boot_setup "$efivars"
efi_byte SetupMode '\x01'
efi_byte SecureBoot '\x01'
reject require_secure_boot_setup "$efivars"
efi_byte SecureBoot ''
reject require_secure_boot_setup "$efivars"
rm "$efivars/SetupMode-$guid"
reject require_secure_boot_setup "$efivars"
efi_byte SetupMode '\x01'
efi_byte SecureBoot '\x00'
(findmnt() { return 1; }; reject require_secure_boot_setup "$efivars")

# Enrollment readback must match the certificate itself in each appropriate
# signature database, including when additional vendor certificates are present.
for name in PK KEK db; do
  mkdir "$keys/$name"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -nodes -subj "/CN=test-$name" -days 1 \
    -keyout "$keys/$name/$name.key" -out "$keys/$name/$name.pem" 2>/dev/null
  openssl x509 -in "$keys/$name/$name.pem" -outform DER |
    base64 -w0 > "$fixture/$name.b64"
done

jq -n --rawfile pk "$fixture/PK.b64" --rawfile kek "$fixture/KEK.b64" \
  --rawfile db "$fixture/db.b64" \
  '{PK:[{Raw:$pk}],KEK:[{Raw:$kek}],DB:[{Raw:"vendor"},{Raw:$db}]}' \
  > "$fixture/expected.json"
sbctl() {
  [[ $* == *list-enrolled-keys* ]] || return 1
  cat "$fixture/enrolled.json"
}

cp "$fixture/expected.json" "$fixture/enrolled.json"
verify_enrolled_keys "$keys"
for name in PK KEK DB; do
  jq --arg name "$name" '.[$name] = [{Raw:"foreign"}]' \
    "$fixture/expected.json" > "$fixture/enrolled.json"
  reject verify_enrolled_keys "$keys"
done
printf 'invalid json\n' > "$fixture/enrolled.json"
reject verify_enrolled_keys "$keys"

# Exercise the real ordering and signing loop with stubbed target-side commands.
exercise_configure() (
  local inject=$1
  require_secure_boot_setup() { printf 'check-mode\n' >> "$fixture/events"; }
  sbctl() {
    printf '%s\n' "$*" >> "$fixture/events"
    case "$1" in
      create-keys|sign) return 0 ;;
      enroll-keys) [[ $inject != enrollment ]] ;;
      *) return 1 ;;
    esac
  }
  sbverify() {
    printf 'verify %s\n' "$3" >> "$fixture/events"
    [[ $1 == --cert && $2 == /var/lib/sbctl/keys/db/db.pem && $inject != signature ]]
  }
  verify_enrolled_keys() {
    printf 'read-back\n' >> "$fixture/events"
    [[ $inject != readback ]] || die 'injected readback failure'
  }
  disable_fwupd_shim() {
    printf 'fwupd-config %s\n' "$1" >> "$fixture/events"
    [[ $inject != fwupd ]]
  }
  configure_secure_boot "$esp"
)

source_loader=/usr/lib/systemd/boot/efi/systemd-bootx64.efi
fwupd_loader=/usr/lib/fwupd/efi/fwupdx64.efi
expected=("$esp/EFI/Linux/arch-linux.efi" "$esp/EFI/Linux/arch-linux-lts.efi"
  "$esp/EFI/systemd/systemd-bootx64.efi" "$esp/EFI/BOOT/BOOTX64.EFI")
for layout in primary fallback; do
  if [[ $layout == fallback ]]; then
    touch "$esp/EFI/systemd/systemd-boot-fallbackx64.efi"
    expected+=("$esp/EFI/systemd/systemd-boot-fallbackx64.efi")
  fi
  : > "$fixture/events"
  exercise_configure none
  {
    printf 'check-mode\ncreate-keys\n'
    printf 'sign -s -o %s.signed %s\n' "$source_loader" "$source_loader"
    printf 'verify %s.signed\n' "$source_loader"
    printf 'sign -s -o %s.signed %s\n' "$fwupd_loader" "$fwupd_loader"
    printf 'verify %s.signed\n' "$fwupd_loader"
    for image in "${expected[@]}"; do
      printf 'sign -s %s\nverify %s\n' "$image" "$image"
    done
    printf 'fwupd-config /etc/fwupd/fwupd.conf\nenroll-keys -m\nread-back\n'
  } > "$fixture/expected-events"
  diff -u "$fixture/expected-events" "$fixture/events"
done

: > "$fixture/events"
reject exercise_configure signature
if grep -q '^enroll-keys' "$fixture/events"; then
  echo 'Firmware enrollment attempted after signing failed' >&2
  exit 1
fi
: > "$fixture/events"
reject exercise_configure fwupd
if grep -q '^enroll-keys' "$fixture/events"; then
  echo 'Firmware enrollment attempted after the fwupd setup failed' >&2
  exit 1
fi
: > "$fixture/events"
reject exercise_configure enrollment
reject exercise_configure readback

# fwupd.conf: the packaged file, an existing section and a missing file.
conf="$fixture/fwupd.conf"
check_fwupd_conf() {
  disable_fwupd_shim "$conf"
  cp "$conf" "$fixture/fwupd-once"
  disable_fwupd_shim "$conf"
  cmp -s "$conf" "$fixture/fwupd-once" || { echo 'fwupd.conf changed on a second run' >&2; exit 1; }
  diff -u - "$conf"
  [[ $(stat -c %a "$conf") == 640 ]] || { echo 'fwupd.conf lost its mode' >&2; exit 1; }
}
cat > "$conf" <<'EOF'
[fwupd]
# use `man 5 fwupd.conf` for documentation
EOF
chmod 640 "$conf"
check_fwupd_conf <<'EOF'
[fwupd]
# use `man 5 fwupd.conf` for documentation

[uefi_capsule]
DisableShimForSecureBoot=true
EOF
cat > "$conf" <<'EOF'
[fwupd]
OnlyTrusted=true

[uefi_capsule]
EnableEfiDebugging=true
DisableShimForSecureBoot = false

[redfish]
DisableShimForSecureBoot=false
EOF
check_fwupd_conf <<'EOF'
[fwupd]
OnlyTrusted=true

[uefi_capsule]
DisableShimForSecureBoot=true
EnableEfiDebugging=true

[redfish]
DisableShimForSecureBoot=false
EOF
rm "$conf"
check_fwupd_conf <<'EOF'
[uefi_capsule]
DisableShimForSecureBoot=true
EOF
