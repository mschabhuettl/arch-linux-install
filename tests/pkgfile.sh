#!/bin/bash
set -euo pipefail

common="$(cd "$(dirname "$0")/../common" && pwd)"
post="$common/01-post-chroot.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# Run only the pkgfile block with stubs; a failed update must abort.
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
pkgfile_steps=$(sed -n '/^if .* pkgfile /,/^fi$/p' "$post")
# shellcheck disable=SC2329 # The extracted block calls these stubs.
for pkgfile_status in 1 0; do
  set +e
  output=$(
    set -e
    HOST_CHROOT_PKGS=(pkgfile)
    systemctl() { [[ $* == 'enable pkgfile-update.timer' ]]; }
    pkgfile() {
      [[ $* == --update ]] || exit 2
      echo pkgfile-called
      return "$pkgfile_status"
    }
    eval "$pkgfile_steps"
    echo reached-end
  )
  status=$?
  set -e
  [[ $(grep -c '^pkgfile-called$' <<< "$output") == 1 ]] || fail 'expected exactly one pkgfile update'
  if [[ $pkgfile_status == 1 ]]; then
    [[ $status == 1 && $output != *reached-end* ]] || fail 'failed pkgfile update did not stop the script'
    [[ $output == *'Command failed -> pkgfile --update'* ]] || fail 'missing pkgfile failure message from run'
  else
    [[ $status == 0 && $output == *reached-end* ]] || fail 'successful pkgfile update stopped the script'
  fi
done
