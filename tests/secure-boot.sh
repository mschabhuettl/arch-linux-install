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

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# Missing or attribute-only variables contain no revocations.
dbx="$efivars/dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
output=$(dbx_is_empty "$efivars" 2>&1) || fail 'missing dbx was not empty'
[[ -z $output ]] || fail 'missing dbx printed an error'
for size in 0 3 4 5 64; do
  truncate -s "$size" "$dbx"
  if (( size <= 4 )); then
    dbx_is_empty "$efivars" || fail "$size-byte dbx was not empty"
  elif dbx_is_empty "$efivars"; then
    fail "$size-byte dbx was reported empty"
  fi
done

# Preparation installs fwupd before fetching metadata, once per command.
pacman() {
  printf 'pacman %s\n' "$*" >> "$fixture/events"
  [[ $# == 4 && $* == '-S --needed --noconfirm fwupd' ]] || fail 'unexpected pacman arguments'
  [[ $inject != pacman ]]
}
fwupdtool() {
  printf 'fwupdtool %s\n' "$*" >> "$fixture/events"
  [[ $# == 1 && $1 == refresh ]] || fail 'unexpected refresh arguments'
  return "$refresh_status"
}
for inject in 0 2 1 3 pacman; do
  refresh_status=0
  [[ $inject == pacman ]] || refresh_status=$inject
  : > "$fixture/events"
  set +e
  output=$(exec 2>&1; set -e; prepare_dbx_update; echo continued)
  status=$?
  set -e
  expected='pacman -S --needed --noconfirm fwupd'
  if [[ $inject != pacman ]]; then expected+=$'\nfwupdtool refresh'; fi
  [[ $(< "$fixture/events") == "$expected" ]] || fail "$inject: wrong preparation order or calls"
  [[ $output != *'FAIL:'* ]] || fail "$inject: $output"
  if [[ $inject != pacman ]]; then
    [[ $output == *'Executing: fwupdtool refresh'* ]] || fail 'refresh is not logged'
  fi
  if [[ $inject == 0 || $inject == 2 ]]; then
    [[ $status == 0 && $output == *continued ]] || fail "$inject: dbx preparation failed"
  else
    [[ $status != 0 && $output != *continued* ]] || fail "$inject: preparation continued after failure"
    if [[ $inject != pacman ]]; then
      [[ $output == *"Command failed -> fwupdtool refresh (status $inject)"* ]] || fail "$inject: missing refresh failure message"
    fi
  fi
done
unset -f pacman

# A nonempty caller input detects missing /dev/null redirections even off a TTY.
fwupdtool() {
  local input
  printf 'fwupdtool %s\n' "$*" >> "$fixture/events"
  if [[ -t 0 ]] || read -r input; then
    fail "fwupdtool stdin is not EOF: ${input:-terminal}"
  fi
  case "$1" in
    get-devices)
      [[ $# == 4 && $* == 'get-devices --json --plugins uefi-dbx' ]] || fail 'unexpected get-devices arguments'
      [[ $inject != get-devices ]] || return 1
      cat "$fixture/devices.json"
      ;;
    update)
      [[ $# == 4 && $* == "update $device_id -y --no-reboot-check" ]] || fail 'unexpected update arguments'
      [[ $inject != update ]] || return 1
      case "$inject" in
        missing|pending|stale) ;;
        attributes) truncate -s 4 "$dbx" ;;
        *) truncate -s 64 "$dbx" ;;
      esac
      ;;
    get-updates)
      [[ $# == 2 && $* == "get-updates $device_id" ]] || fail 'unexpected get-updates arguments'
      echo 'update check output'
      echo 'update check diagnostic' >&2
      case "$inject" in
        pending|stale) return 0 ;;
        check-1) return 1 ;;
        check-3) return 3 ;;
        *) return 2 ;;
      esac
      ;;
    *) fail "unexpected fwupdtool call: $*" ;;
  esac
}
help='The installed system is complete and boots without it. Fill the list later on the running system: fwupdmgr refresh && fwupdmgr update'
for inject in none populated another-id get-devices no-device two-devices malformed-id invalid-json update missing attributes pending stale check-1 check-3; do
  device_id=0123456789abcdef0123456789abcdef01234567
  [[ $inject != another-id ]] || device_id=abcdef0123456789abcdef0123456789abcdef01
  jq -n --arg id "$device_id" '{Devices:[{Plugin:"other",DeviceId:"ignored"},{Plugin:"uefi_dbx",DeviceId:$id}]}' > "$fixture/devices.json"
  case "$inject" in
    no-device) echo '{"Devices":[{"Plugin":"other","DeviceId":"ignored"}]}' > "$fixture/devices.json" ;;
    two-devices) jq '.Devices += [.Devices[1]]' "$fixture/devices.json" > "$fixture/two.json"; mv "$fixture/two.json" "$fixture/devices.json" ;;
    malformed-id) echo '{"Devices":[{"Plugin":"uefi_dbx","DeviceId":"not-an-id"}]}' > "$fixture/devices.json" ;;
    invalid-json) echo invalid > "$fixture/devices.json" ;;
  esac
  rm -f "$dbx"
  if [[ $inject == populated || $inject == stale ]]; then truncate -s 64 "$dbx"; fi
  : > "$fixture/events"
  set +e
  output=$(exec 2>&1; set -e; update_dbx "$efivars" <<< 'caller input'; echo continued)
  status=$?
  set -e
  expected='fwupdtool get-devices --json --plugins uefi-dbx'
  case "$inject" in
    get-devices|no-device|two-devices|malformed-id|invalid-json) ;;
    *) expected+=$'\n'"fwupdtool update $device_id -y --no-reboot-check" ;;
  esac
  case "$inject" in
    get-devices|no-device|two-devices|malformed-id|invalid-json|update) ;;
    *) expected+=$'\n'"fwupdtool get-updates $device_id" ;;
  esac
  [[ $(< "$fixture/events") == "$expected" ]] || fail "$inject: wrong dbx calls"
  [[ $output != *'FAIL:'* ]] || fail "$inject: $output"
  case "$inject" in
    get-devices|no-device|two-devices|malformed-id|invalid-json|update) ;;
    *)
      [[ $output == *'update check diagnostic'* && $output != *'update check output'* ]] ||
        fail "$inject: wrong get-updates output redirection"
      ;;
  esac
  case "$inject" in
    none|populated|another-id)
      [[ $status == 0 && $output == *continued && -f $dbx && $(stat -c %s "$dbx") -gt 4 ]] || fail "$inject: dbx update failed"
      [[ $output == *"Executing: fwupdtool update $device_id -y --no-reboot-check"* ]] || fail 'dbx update is not logged'
      ;;
    *)
      [[ $status != 0 && $output != *continued* ]] || fail "$inject: dbx failure did not stop the script"
      [[ $output == *"$help" ]] || fail "$inject: missing dbx recovery help"
      ;;
  esac
  case "$inject" in
    pending|stale)
      [[ $output == *"fwupd still offers a UEFI dbx update, so the update was not installed. $help" ]] ||
        fail "$inject: missing dbx update still offered message"
      ;;
    check-1|check-3)
      [[ $output == *"Cannot check the UEFI dbx update (status ${inject#check-}). $help" ]] ||
        fail "$inject: missing dbx check failure message"
      ;;
  esac
done
unset -f fwupdtool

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

findmnt() { [[ $* == "-rn -t efivarfs -O rw --mountpoint $efivars" ]]; }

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
# One of the two variables is missing while the other allows the setup.
efi_byte SecureBoot '\x00'
require_secure_boot_setup "$efivars"
rm "$efivars/SetupMode-$guid"
reject require_secure_boot_setup "$efivars"
efi_byte SetupMode '\x01'
require_secure_boot_setup "$efivars"
rm "$efivars/SecureBoot-$guid"
reject require_secure_boot_setup "$efivars"
efi_byte SecureBoot '\x00'
efi_byte SetupMode ''
reject require_secure_boot_setup "$efivars"
efi_byte SetupMode '\x01'
require_secure_boot_setup "$efivars"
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
  [[ $* == '--json list-enrolled-keys' ]] || return 1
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
  umask 022
  require_secure_boot_setup() { printf 'check-mode\n' >> "$fixture/events"; }
  sbctl() {
    printf '%s\n' "$*" >> "$fixture/events"
    case "$1" in
      create-keys)
        [[ $(umask) == 0077 ]] || { echo 'Secure Boot keys are created without umask 077' >&2; exit 1; }
        ;;
      sign) return 0 ;;
      enroll-keys) [[ $inject != enrollment ]] ;;
      *) return 1 ;;
    esac
  }
  sbverify() {
    printf 'verify %s\n' "$3" >> "$fixture/events"
    [[ $1 == --cert && $2 == /var/lib/sbctl/keys/db/db.pem && $inject != signature &&
      $inject != "signature of $3" ]]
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
# A single file whose signature does not verify stops the enrollment too.
for image in "$source_loader.signed" "$fwupd_loader.signed" "${expected[@]}"; do
  : > "$fixture/events"
  reject exercise_configure "signature of $image"
  if grep -q '^enroll-keys' "$fixture/events"; then
    echo "Firmware enrollment attempted with a bad signature of $image" >&2
    exit 1
  fi
done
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

# The actual installer tail registers first and only removes old entries after
# Secure Boot succeeds. Stubs keep this test entirely in the fixture directory.
tail_steps=$(sed -n '/^echo boot-entry > /,/^remove_other_firmware_entries /p' "$common/01-post-chroot.sh")
[[ -n $tail_steps ]] || { echo 'Missing final firmware steps' >&2; exit 1; }
: > "$fixture/secure-boot.sh"
for inject in none secure-boot; do
  rm -f "$fixture/new-entry" "$fixture/configured"
  touch "$fixture/old-entry"
  set +e
  output=$(
    exec 2>&1
    set -e
    # shellcheck disable=SC2034 # Read by the extracted installer steps.
    SCRIPT_DIR=$fixture SECURE_BOOT=1 esp_uuid=test
    register_firmware_loader() { touch "$fixture/new-entry"; }
    configure_secure_boot() {
      [[ -e $fixture/new-entry && -e $fixture/old-entry ]] || die 'Secure Boot ran without both old and new entries'
      [[ $inject != secure-boot ]] || die 'injected Secure Boot failure'
      touch "$fixture/configured"
    }
    remove_other_firmware_entries() {
      [[ -e $fixture/new-entry && -e $fixture/configured ]] || die 'Old entries removed before registration or Secure Boot'
      rm "$fixture/old-entry"
    }
    eval "$tail_steps"
  )
  status=$?
  set -e
  if [[ $inject == none ]]; then
    [[ $status == 0 && ! -e $fixture/old-entry ]] || { echo "Final firmware steps failed: $output" >&2; exit 1; }
  else
    [[ $status != 0 && -e $fixture/new-entry && -e $fixture/old-entry &&
       $(cat "$fixture/stage") == secure-boot ]] || { echo 'Secure Boot failure lost boot entries or its stage' >&2; exit 1; }
  fi
done
