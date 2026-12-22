#!/bin/bash
# Functions replace findmnt, efibootmgr and bootctl.
# shellcheck disable=SC2329
set -euo pipefail
# Register the new loader before removing other boot entries. Run the helpers
# on a directory of files in place of the firmware variables.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
vars="$work/efivars"
guid=8be4df61-93ca-11d2-aa0d-00e098032b8c
uuid=11111111-2222-3333-4444-555555555555
other=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

findmnt() {
  [[ $* == "-nro FSTYPE --target $vars" ]] || fail "unexpected call: findmnt $*"
  echo "$fstype"
}
efibootmgr() {
  local file
  printf 'efibootmgr %s\n' "$*" >> "$work/calls"
  case "$*" in
    -v)
      [[ ! -e $work/listing-fails ]] || return 1
      if [[ $recreates == 1 && -e $work/deleted ]]; then
        : > "Boot2001-$guid"
      fi
      [[ ! -e BootOrder-$guid ]] || printf 'BootOrder: %s\n' "$(cat "BootOrder-$guid")"
      for file in Boot????-"$guid"; do
        [[ -e $file ]] || continue
        case "${file:4:4}" in
          000A) printf 'Boot000A%s Linux Boot Manager\tHD(2,GPT,%s,0x800,0x200000)/File(%s)\n' \
                  "$active" "$listed_uuid" '\EFI\systemd\systemd-bootx64.efi' ;;
          000B)
            [[ $hides != 1 || ! -e $work/registered ]] || continue
            printf 'Boot000B* Fallback Linux Boot Manager\tHD(2,GPT,%s,0x800,0x200000)/%s\n' \
                  "$uuid" '\EFI\systemd\systemd-boot-fallbackx64.efi' ;;
          0003) printf 'Boot0003* Linux Boot Manager\tHD(2,GPT,%s,0x800,0x200000)/File(%s)\n' \
                  "$other" '\EFI\systemd\systemd-bootx64.efi' ;;
          00AF) echo 'Boot00AF  Inactive USB' ;;
          2001) echo 'Boot2001* Network boot' ;;
          2002) ;; # Unreadable variable omitted by efibootmgr.
          *) printf 'Boot%s* Firmware setup\n' "${file:4:4}" ;;
        esac
      done
      ;;
    '-q -N') [[ $keeps == BootNext ]] || rm "BootNext-$guid" ;;
    '-q -o '*) [[ $keeps == BootOrder ]] || printf '%s\n' "$3" > "BootOrder-$guid" ;;
    '-q -b '????' -B')
      [[ ${3^^} != 000A && ${3^^} != 000B ]] || fail 'the new loader entry was deleted'
      [[ $deletion_fails != "$3" ]] || return 1
      [[ $keeps == "$3" ]] || rm "Boot${3^^}-$guid"
      : > "$work/deleted"
      if [[ $vanishes == 1 ]]; then
        rm -f "Boot000B-$guid"
        printf '000a\n' > "BootOrder-$guid"
      fi
      ;;
    *) fail "unexpected call: efibootmgr $*" ;;
  esac
}
bootctl() {
  printf 'bootctl %s\n' "$*" >> "$work/calls"
  [[ $* == '--esp-path=/boot --variables=yes install' ]] || fail "unexpected call: bootctl $*"
  [[ $registers != nothing ]] || return 1
  : > "Boot000A-$guid"
  printf '000A,0000,0003\n' > "BootOrder-$guid"
  [[ $registers != fallback ]] || : > "Boot000B-$guid"
}

# replace EXPECTED_STATUS FILE...: run both helpers with these variables.
replace() {
  local expected=$1 status=0 file
  shift
  rm -rf -- "$vars" "$work/calls" "$work/deleted" "$work/registered" "$work/loader-ids"
  mkdir "$vars"
  for file in "$@"; do
    : > "$vars/$file-$guid"
  done
  : > "$work/calls"
  # A separate shell keeps errexit enabled in the helpers under test.
  set +e
  output=$(
    exec 2>&1
    set -e
    register_firmware_loader "$uuid" "$vars" "$work/loader-ids"
    : > "$work/registered"
    case $ids_state in
      missing) rm "$work/loader-ids" ;;
      valid) ;;
      *) printf '%s' "$ids_state" > "$work/loader-ids" ;;
    esac
    remove_other_firmware_entries "$uuid" "$vars" "$work/loader-ids"
  )
  status=$?
  set -e
  [[ $status == "$expected" ]] || fail "status $status, expected $expected: $output"
}
calls() {
  diff -u - "$work/calls" || fail 'unexpected calls'
}
defaults() {
  fstype=efivarfs keeps='' registers=one listed_uuid=$uuid active='*'
  deletion_fails='' recreates=0 hides=0 vanishes=0 ids_state=valid
  rm -f "$work/listing-fails"
}
new_loader_survives() {
  [[ -e $vars/Boot000A-$guid ]] || fail 'the new loader entry is missing'
  ! grep -qiE 'efibootmgr -q -b 000[ab] -B' "$work/calls" || fail 'the new loader entry was deleted'
}

# Inactive entries outside BootOrder, a loader on another ESP, firmware setup,
# network boot and an unreadable variable are removed, but never the new loader.
defaults
replace 0 Boot0000 Boot0003 Boot00AF Boot2001 Boot2002 BootNext BootOrder
calls <<'CALLS'
efibootmgr -v
bootctl --esp-path=/boot --variables=yes install
efibootmgr -v
efibootmgr -v
efibootmgr -q -o 000a
efibootmgr -q -N
efibootmgr -v
efibootmgr -q -b 0000 -B
efibootmgr -q -b 0003 -B
efibootmgr -q -b 00AF -B
efibootmgr -q -b 2001 -B
efibootmgr -q -b 2002 -B
efibootmgr -v
CALLS
[[ $(cd "$vars" && echo *) == "Boot000A-$guid BootOrder-$guid" ]] || fail 'old variables are left'
[[ $(cat "$vars/BootOrder-$guid") == 000a ]] || fail 'incorrect final BootOrder'
new_loader_survives

# Empty firmware and an optional fallback both work.
replace 0
new_loader_survives
registers=fallback
replace 0 Boot0003 BootNext BootOrder
[[ $(cat "$work/loader-ids") == 000a,000b ]] || fail 'registered loader IDs were not saved'
[[ -e $vars/Boot000B-$guid && $(cat "$vars/BootOrder-$guid") == 000a,000b ]] || fail 'fallback or BootOrder is wrong'
new_loader_survives
defaults

# Variables of other kinds are not touched.
replace 0 Boot0000 BootCurrent Timeout
[[ -e $vars/BootCurrent-$guid && -e $vars/Timeout-$guid ]] || fail 'another variable was deleted'

# No writable firmware variables: nothing is called.
fstype=tmpfs
replace 1 Boot0000
[[ $output == *'Writable UEFI firmware variables are required.'* ]] || fail "unexpected message: $output"
calls < /dev/null
defaults

# The entries cannot be read: nothing is deleted.
: > "$work/listing-fails"
replace 1 Boot0000 BootOrder
[[ $output == *'Cannot read UEFI boot entries.'* ]] || fail "unexpected message: $output"
[[ -e $vars/Boot0000-$guid && -e $vars/BootOrder-$guid ]] || fail 'deleted without a listing'
defaults

# A failed registration leaves all old entries and selections untouched.
registers=nothing
replace 1 Boot0000 Boot0003 BootNext BootOrder
[[ $output == *'Command failed -> bootctl'* ]] || fail "unexpected message: $output"
[[ $(cd "$vars" && echo *) == "Boot0000-$guid Boot0003-$guid BootNext-$guid BootOrder-$guid" ]] || fail 'bootctl failure removed old variables'
! grep -q '^efibootmgr -q' "$work/calls" || fail 'changed old variables after bootctl failure'
defaults

# A loader on another ESP or an inactive loader is not sufficient.
for invalid in esp inactive; do
  if [[ $invalid == esp ]]; then listed_uuid=$other; else active=' '; fi
  replace 1 Boot0003 BootNext BootOrder
  [[ $output == *'Expected an active systemd-boot entry'* ]] || fail "unexpected message: $output"
  [[ -e $vars/Boot0003-$guid && -e $vars/BootNext-$guid ]] || fail 'deleted before confirming the loader'
  ! grep -q '^efibootmgr -q' "$work/calls" || fail 'changed variables without an active loader'
  defaults
done

# A missing fallback in the next listing must not become a deletion target.
registers=fallback hides=1
replace 1 Boot0003 BootNext BootOrder
[[ $output == *'Registered loader entries changed.'* ]] || fail "unexpected message: $output"
[[ -e $vars/Boot000B-$guid && -e $vars/Boot0003-$guid ]] || fail 'missing fallback listing caused a deletion'
! grep -q '^efibootmgr -q' "$work/calls" || fail 'changed firmware after the fallback disappeared from the listing'
defaults

# The recorded IDs are required and must be comma-separated four-digit hex IDs.
for ids_state in missing '' 000 000g '000a,' ',000a' '000a 000b' $'000a\n000b'; do
  replace 1 Boot0003 BootNext BootOrder
  [[ $output == *'registered loader IDs.'* ]] || fail "unexpected IDs message: $output"
  [[ -e $vars/Boot0003-$guid ]] || fail 'invalid IDs file caused a deletion'
  ! grep -q '^efibootmgr -q' "$work/calls" || fail 'changed firmware with a missing or invalid IDs file'
done
defaults

# The final check still requires a fallback recorded during registration.
registers=fallback vanishes=1
replace 1 Boot0003
[[ $output == *'Registered loader entries changed.'* ]] || fail "unexpected message: $output"
defaults

# A failed deletion leaves only the new loader IDs in BootOrder and no BootNext.
deletion_fails=0003
replace 1 Boot0003 BootNext BootOrder
[[ $output == *'Command failed -> efibootmgr -q -b 0003 -B'* ]] || fail "unexpected message: $output"
[[ -e $vars/Boot0003-$guid && $(cat "$vars/BootOrder-$guid") == 000a ]] || fail 'deletion failure lost the old entry or new BootOrder'
[[ ! -e $vars/BootNext-$guid ]] || fail 'BootNext survived until a failed deletion'
new_loader_survives
defaults

# Firmware may retain an entry or selection despite reporting success.
for kept in 0003 BootNext BootOrder; do
  keeps=$kept
  replace 1 Boot0003 BootNext BootOrder
  if [[ $kept == BootNext || $kept == BootOrder ]]; then
    [[ -e $vars/Boot0003-$guid ]] || fail "$kept was not checked before deletion"
    ! grep -q '^efibootmgr -q -b' "$work/calls" || fail "$kept was not checked before deletion"
  fi
  if [[ $kept == BootOrder ]]; then
    [[ $output == *'UEFI did not retain the registered loader BootOrder.'* ]] || fail "$kept kept: $output"
  else
    [[ $output == *'UEFI retained old boot entries or boot selections.'* ]] || fail "$kept kept: $output"
  fi
  new_loader_survives
done
defaults

# An entry recreated at readback is caught by the final verification.
recreates=1
replace 1 Boot2001
[[ $output == *'Expected the active systemd-boot entry first'* ]] || fail "unexpected message: $output"
new_loader_survives
