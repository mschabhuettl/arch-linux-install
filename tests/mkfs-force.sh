#!/bin/bash
set -euo pipefail
# Format known data on a terminal with the games drive's actual options.

common="$(cd "$(dirname "$0")/../common" && pwd)"
for command in mke2fs mkfs.ext4 script timeout truncate blkid; do
  if ! command -v "$command" > /dev/null; then
    echo "tests/mkfs-force.sh: $command is not installed, skipping." >&2
    exit 0
  fi
done
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

options=$(sed -n 's|^  run mkfs.ext4 \(.*\) /dev/mapper/cryptgames$|\1|p' "$common/games-drive.sh")
[[ -n $options && $(wc -l <<< "$options") == 1 ]] || fail 'expected one games mkfs.ext4 call'
# libmagic recognises these bytes as an OpenPGP Secret Key.
printf '\x95\x01\x58\x04\x60\x00\x00\x00\x01\x08\x00' > "$work/image"
truncate -s 64M "$work/image"
# Control: without -F this mke2fs asks. Otherwise the test would prove nothing.
printf -v command 'mkfs.ext4 %q' "$work/image"
output=$(LC_ALL=C SHELL=/bin/bash timeout 20 script -qec "$command" /dev/null < /dev/null 2>&1) || true
if [[ $output != *'Proceed anyway'* ]]; then
  echo "tests/mkfs-force.sh: this mke2fs does not ask about known data, skipping." >&2
  exit 0
fi
printf -v command 'mkfs.ext4 %s %q' "$options" "$work/image"
status=0
output=$(LC_ALL=C SHELL=/bin/bash timeout 20 script -qec "$command" /dev/null < /dev/null 2>&1) || status=$?
[[ $status == 0 ]] || fail "mkfs.ext4 exited with status $status: $output"
[[ $output != *'Proceed anyway'* ]] || fail "mkfs.ext4 asked to proceed: $output"
[[ $(blkid -p -s TYPE -o value "$work/image") == ext4 ]] || fail 'the image does not contain ext4'
echo 'mkfs-force: passed'
