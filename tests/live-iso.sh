#!/bin/bash
set -euo pipefail
# The installer must refuse to run anywhere but on the Arch live ISO, before
# it does anything else and also as root.

repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../common/lib.sh
source "$repo/common/lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# The live ISO: its initramfs created /run/archiso/cowspace.
mkdir -p "$work/iso/archiso/cowspace"
(require_live_iso "$work/iso") || fail 'the live ISO was rejected'

# An installed system, and one where only /run/archiso exists.
mkdir -p "$work/installed" "$work/half/archiso"
for run in "$work/installed" "$work/half"; do
  if output=$( (require_live_iso "$run") 2>&1); then
    fail "accepted ${run##*/}"
  fi
  [[ $output == *'not the Arch Linux live ISO'* ]] || fail "unexpected message: $output"
done

# This machine is no live ISO, so the installer itself must stop here with
# that message, whoever runs it, and must not get as far as its other checks.
[[ ! -e /run/archiso ]] || { echo 'Skipping the run of 00-pre-chroot.sh: this is a live ISO.'; exit 0; }
pre="$repo/common/00-pre-chroot.sh"
for args in '' nb nb-nee pc no-such-host; do
  status=0
  # shellcheck disable=SC2086 # No argument at all in the first round.
  output=$(bash "$pre" $args 2>&1 < /dev/null) || status=$?
  [[ $status == 1 && $output == *'not the Arch Linux live ISO'* ]] ||
    fail "00-pre-chroot.sh $args: status $status: $output"
  [[ $(wc -l <<< "$output") == 1 ]] || fail "00-pre-chroot.sh $args did more than refuse: $output"
done

# The check comes before the root check, the host env and every command.
checked=$(grep -n -m1 '^require_live_iso$' "$pre" | cut -d: -f1) || fail '00-pre-chroot.sh has no live ISO check'
for later in '^require_root$' '^source ".HOST_ENV"$' '^run ' 'read -r -p'; do
  line=$(grep -n -m1 -- "$later" "$pre" | cut -d: -f1) || fail "00-pre-chroot.sh has no line matching $later"
  (( checked < line )) || fail "the live ISO check comes after $later"
done
