#!/bin/bash
# A function replaces blkid.
# shellcheck disable=SC2329
set -euo pipefail
# The kernel command line and the fstab are built from UUIDs that blkid
# reports. If blkid cannot report one, the installer must say so and stop.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

blkid() {
  [[ "$*" == '-s UUID -o value /dev/vg/swap' ]] || fail "unexpected blkid call: $*"
  echo 2c96f615-b3a0-4fe4-b198-83bd2ace0cd7
}
[[ $(device_tag UUID /dev/vg/swap) == 2c96f615-b3a0-4fe4-b198-83bd2ace0cd7 ]] || fail 'the UUID was not returned'
blkid() {
  [[ "$*" == '-s PARTUUID -o value /dev/nvme0n1p2' ]] || return 2
  echo 0a1b2c3d-01
}
[[ $(device_tag PARTUUID /dev/nvme0n1p2) == 0a1b2c3d-01 ]] || fail 'the PARTUUID was not returned'

# blkid finds no such tag: status 2 and no output. A script under `set -e`
# stops at the assignment, and the message reaches the terminal instead of
# the variable.
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cat > "$work/script.sh" <<SCRIPT
set -euo pipefail
source "$common/lib.sh"
blkid() { return 2; }
LUKS_UUID=\$(device_tag UUID /dev/nvme0n1p3)
echo "went on with rd.luks.name=\$LUKS_UUID=cryptlvm"
SCRIPT
status=0
bash "$work/script.sh" > "$work/out" 2> "$work/err" || status=$?
[[ $status == 1 ]] || fail "a missing UUID did not stop the script: status $status, $(< "$work/out")"
[[ ! -s $work/out ]] || fail "unexpected output: $(< "$work/out")"
[[ $(< "$work/err") == *'Cannot read the UUID of /dev/nvme0n1p3.' ]] || fail "missing message: $(< "$work/err")"

# An empty answer is as useless.
blkid() { echo; }
if output=$( (device_tag PARTUUID /dev/nvme0n1p2) 2>&1); then
  fail 'an empty PARTUUID was accepted'
fi
[[ $output == *'Cannot read the PARTUUID of /dev/nvme0n1p2.' ]] || fail "missing message: $output"

# No installer script asks blkid directly.
if grep -n 'blkid -' "$common"/0*.sh; then
  fail 'a direct blkid call is left'
fi
[[ $(grep -c '^LUKS_UUID=.(device_tag UUID ' "$common/01-post-chroot.sh") == 1 ]] ||
  fail '01-post-chroot.sh does not read the LUKS UUID with device_tag'
