#!/bin/bash
# A function replaces arch-chroot.
# shellcheck disable=SC2329,SC2016
set -euo pipefail
# Whatever can fail for reasons outside the machine must fail before the
# first disk prompt of 00-pre-chroot.sh, not after the disks are erased.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
script="$common/00-pre-chroot.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
# shellcheck source=lib/blocks.sh
source "$(dirname "$0")/lib/blocks.sh"

# The line of the only match of a pattern in 00-pre-chroot.sh.
line_of() {
  local lines
  lines=$(grep -n -- "$1" "$script" | cut -d: -f1)
  [[ $lines =~ ^[0-9]+$ ]] || fail "expected one line matching '$1', got: ${lines//$'\n'/ }"
  echo "$lines"
}

first_prompt=$(grep -n -m1 'read -r -p' "$script" | cut -d: -f1)
for step in \
  '^require_arch_chroot_systemd_run$' \
  '^  add_cache_server_if_reachable /etc/pacman.conf install$' \
  '^  add_cache_server_if_reachable /etc/pacman.conf$' \
  '^run reflector ' \
  '^run pacman -Syy --needed --noconfirm archlinux-keyring$' \
  '^run bash .*/preflight\.sh'; do
  at=$(line_of "$step")
  (( at < first_prompt )) || fail "'$step' runs after the first disk prompt"
  # Each step runs on every installation: the two cache lines are the two
  # branches of one switch, the others stand outside every block.
  case "$step" in
    '^  add_cache_server_if_reachable '*)
      inside_block "$script" "$at" "'$step'" 'if [[ "$HOME_CACHE" != static ]]; then' else ;;
    *) top_level "$script" "$at" "'$step'" ;;
  esac
done
# The preflight resolves the packages through the mirrors chosen here.
(( $(line_of '^run reflector ') < $(line_of '^run bash .*/preflight\.sh') )) ||
  fail 'the preflight runs before the mirrors are chosen'
# Nothing else refreshes the databases later.
[[ $(grep -c 'pacman -Sy' "$script") == 1 ]] || fail 'another pacman -Sy in 00-pre-chroot.sh'

# arch-chroot must have the -S option that the installer uses after the erase.
arch-chroot() {
  cat <<'HELP'
usage: arch-chroot chroot-dir [command] [arguments...]

    -h                  Print this help message
    -S                  Perform chroot using systemd-run
    -N                  Run in unshare mode as a regular user
HELP
}
(require_arch_chroot_systemd_run) || fail 'arch-chroot with -S was rejected'

# arch-install-scripts 28 has no -S. Its help still mentions other options.
arch-chroot() {
  cat <<'HELP'
usage: arch-chroot chroot-dir [command] [arguments...]

    -h                  Print this help message
    -N                  Run in unshare mode as a regular user
    -u <user>[:group]   Specify non-root user and optional group to use

If your chroot target is not a mountpoint, see mount -S.
HELP
}
output=$( (require_arch_chroot_systemd_run) 2>&1) && fail 'arch-chroot without -S was accepted'
[[ $output == *'no -S option'* ]] || fail "unexpected message: $output"

arch-chroot() { return 1; }
if (require_arch_chroot_systemd_run) > /dev/null 2>&1; then
  fail 'a failing arch-chroot -h was accepted'
fi
