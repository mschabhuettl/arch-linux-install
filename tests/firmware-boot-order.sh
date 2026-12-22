#!/bin/bash
set -eu
source "$(dirname "$0")/../common/lib.sh"

uuid=11111111-2222-3333-4444-555555555555
device="HD(2,GPT,$uuid,0x800,0x200000)"
primary=$(printf 'Boot000A* Linux Boot Manager\t%s/File(%s)' "$device" '\EFI\systemd\systemd-bootx64.efi')
fallback=$(printf 'Boot000B* Fallback Linux Boot Manager\t%s/%s' "$device" '\EFI\systemd\systemd-boot-fallbackx64.efi')

check() {
  local name=$1 expected=$2 raw_count=$3 actual=reject
  shift 3
  if firmware_has_loader "$uuid" "$raw_count" < <(printf '%s\n' "$@"); then
    actual=accept
  fi
  if [[ $actual != "$expected" ]]; then
    printf '%s: expected %s, got %s\n' "$name" "$expected" "$actual" >&2
    exit 1
  fi
}

check primary-only accept 1 'BootOrder: 000A' "$primary"
check primary-and-fallback accept 2 'BootOrder: 000A,000B' "$primary" "$fallback"
check unordered-listing accept 2 'BootOrder: 000A,000B' "$fallback" "$primary"
check reversed-order reject 2 'BootOrder: 000B,000A' "$primary" "$fallback"
check fallback-only reject 1 'BootOrder: 000B' "$fallback"
check inactive-fallback reject 2 'BootOrder: 000A,000B' "$primary" "${fallback/000B\*/000B }"
check wrong-esp reject 2 'BootOrder: 000A,000B' "$primary" "${fallback/$uuid/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa}"
check wrong-path reject 2 'BootOrder: 000A,000B' "$primary" "${fallback/systemd-boot-fallbackx64/other}"
check unlisted-variable reject 3 'BootOrder: 000A,000B' "$primary" "$fallback"
check extra-entry reject 3 'BootOrder: 000A,000B,000C' "$primary" "$fallback" 'Boot000C* USB'
check extra-entry-outside-the-order reject 3 'BootOrder: 000A,000B' "$primary" "$fallback" 'Boot000C* USB'
check extra-entry-without-fallback reject 2 'BootOrder: 000A' "$primary" 'Boot000C* USB'

# The same parser selects what removal must keep, without requiring the final
# BootOrder or rejecting other entries that have not been removed yet.
ids=$(firmware_loader_ids "$uuid" < <(printf '%s\n' 'BootOrder: 000C,000B,000A' \
  'Boot000C* USB' "$fallback" "$primary"))
[[ $ids == 000a,000b ]] || { echo "wrong loader IDs: $ids" >&2; exit 1; }
if firmware_loader_ids "$uuid" <<< "${primary/000A\*/000A }"; then
  echo 'inactive primary selected for retention' >&2
  exit 1
fi
# Matching duplicate entries must never be selected for deletion, even though
# the strict final verification still rejects more than primary and fallback.
duplicate=${primary/000A/000C}
ids=$(firmware_loader_ids "$uuid" < <(printf '%s\n' "$primary" "$duplicate" "$fallback"))
[[ $ids == 000a,000c,000b ]] || { echo "duplicate loader omitted: $ids" >&2; exit 1; }
check duplicate-primary reject 3 'BootOrder: 000A,000C,000B' "$primary" "$duplicate" "$fallback"
