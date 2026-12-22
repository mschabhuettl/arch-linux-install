#!/bin/bash
# Stubs replace the commands that prepare_chroot_tmp calls.
# shellcheck disable=SC2329
set -euo pipefail
# arch-chroot -S gives the chroot a /tmp with mode 0755 that only root can
# write. Check that prepare_chroot_tmp opens it for the new user, who builds
# yay and the AUR packages there, leaves a regular /tmp alone, and that
# 01-post-chroot.sh calls it first.

repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../common/lib.sh
source "$repo/common/lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# What findmnt reports for the directory: a file system type, or nothing and
# a failure if it is no mount point.
fstype=tmpfs
findmnt() {
  [[ $* == "-nro FSTYPE --mountpoint $work/tmp" ]] || fail "unexpected call: findmnt $*"
  [[ -n $fstype ]] && printf '%s\n' "$fstype"
}
mount() { printf '%s\n' "$*" >> "$work/mount.log"; }

# prepare MODE runs the helper on a directory with MODE and prints the new
# mode and the mount calls.
prepare() {
  rm -rf "$work/tmp" "$work/mount.log"
  mkdir -m "$1" "$work/tmp"
  prepare_chroot_tmp "$work/tmp" > /dev/null
  printf '%s|%s\n' "$(stat -c %a "$work/tmp")" "$(cat "$work/mount.log" 2> /dev/null || true)"
}

# The private tmpfs of the systemd service: mode 0755 and 10% of the RAM.
[[ $(prepare 755) == "1777|-o remount,size=50% $work/tmp" ]] || fail "arch-chroot -S: $(prepare 755)"
# A chroot without -S has a regular /tmp, which must stay untouched.
[[ $(prepare 1777) == '1777|' ]] || fail "regular /tmp: $(prepare 1777)"
# A directory or another file system at /tmp only gets the mode.
fstype=
[[ $(prepare 755) == '1777|' ]] || fail "no mount point: $(prepare 755)"
fstype=ext4
[[ $(prepare 755) == '1777|' ]] || fail "ext4 at /tmp: $(prepare 755)"

# A failing remount stops the installation.
fstype=tmpfs
mount() { return 1; }
if (prepare 755) > /dev/null 2>&1; then
  fail 'a failed remount was ignored'
fi

# The chroot part prepares /tmp before the first command of the new user.
post="$repo/common/01-post-chroot.sh"
prepared=$(grep -n -m1 '^prepare_chroot_tmp$' "$post" | cut -d: -f1) || fail '01-post-chroot.sh does not prepare /tmp'
first_user=$(grep -n -m1 'setpriv --reuid' "$post" | cut -d: -f1)
(( prepared < first_user )) || fail '01-post-chroot.sh prepares /tmp after the first user command'
