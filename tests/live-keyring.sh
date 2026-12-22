#!/bin/bash
# Functions replace systemctl and sleep, and a pattern names a variable of
# the script.
# shellcheck disable=SC2329,SC2016
set -euo pipefail
# The live ISO fills pacman's keyring in pacman-init.service after its start.
# The installer must wait for that before its first pacman transaction, and
# stop with a message if the keyring does not become ready.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# The service becomes active at the poll with the number in $work/active-at,
# and it has failed if $work/failed exists.
systemctl() {
  local polls
  case "$*" in
    'is-active --quiet pacman-init.service')
      polls=$(( $(< "$work/polls") + 1 ))
      echo "$polls" > "$work/polls"
      (( polls >= $(< "$work/active-at") )) ;;
    'is-failed --quiet pacman-init.service')
      [[ -e $work/failed ]] ;;
    *) fail "unexpected systemctl call: $*" ;;
  esac
}
sleep() {
  [[ $1 == 2 ]] || fail "unexpected sleep: $*"
  echo >> "$work/sleeps"
}
# wait_keyring ACTIVE_AT [LIMIT]: run the wait in a subshell, as die exits.
wait_keyring() {
  echo 0 > "$work/polls"
  : > "$work/sleeps"
  echo "$1" > "$work/active-at"
  status=0
  output=$( (wait_for_live_keyring "${@:2}") 2>&1) || status=$?
}
slept() {
  wc -l < "$work/sleeps"
}

# The keyring is ready: no waiting.
wait_keyring 1
[[ $status == 0 && -z $output && $(slept) == 0 ]] || fail "ready keyring: status $status, $(slept) sleeps: $output"

# It becomes ready at the fourth poll.
wait_keyring 4
[[ $status == 0 && -z $output && $(slept) == 3 ]] || fail "late keyring: status $status, $(slept) sleeps: $output"

# It never becomes ready: the installer stops after the limit, 120 seconds
# unless another one is given.
wait_keyring 1000
[[ $status == 1 && $output == *'pacman-init.service of the live ISO is not active after 120 seconds'* ]] ||
  fail "silent keyring: status $status: $output"
[[ $(slept) == 60 ]] || fail "silent keyring: waited $(( $(slept) * 2 )) seconds"
wait_keyring 1000 10
[[ $status == 1 && $output == *'not active after 10 seconds'* && $(slept) == 5 ]] ||
  fail "silent keyring with a limit of 10: status $status, $(slept) sleeps: $output"
# Ready at the last poll within the limit.
wait_keyring 6 10
[[ $status == 0 && $(slept) == 5 ]] || fail "keyring ready at the limit: status $status, $(slept) sleeps"

# The service has failed: the installer stops at once.
touch "$work/failed"
wait_keyring 1000
[[ $status == 1 && $output == *'pacman-init.service of the live ISO has failed'* && $(slept) == 0 ]] ||
  fail "failed keyring service: status $status, $(slept) sleeps: $output"

# 00-pre-chroot.sh waits right before its first pacman transaction.
pre="$common/00-pre-chroot.sh"
wait_line=$(grep -n -x 'wait_for_live_keyring' "$pre" | cut -d: -f1)
[[ $wait_line =~ ^[0-9]+$ ]] || fail '00-pre-chroot.sh does not wait for the keyring exactly once at top level'
first_pacman=$(grep -n -m1 -E '^ *(run )?(pacman|pacstrap|bash "\$SCRIPT_DIR/preflight\.sh") ' "$pre" | cut -d: -f1)
(( first_pacman == wait_line + 2 )) || fail "the first pacman call in line $first_pacman does not follow the wait in line $wait_line"
