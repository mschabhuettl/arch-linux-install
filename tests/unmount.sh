#!/bin/bash
# The tested function calls these stubs instead of system commands.
# shellcheck disable=SC2329
set -euo pipefail

source "$(dirname "$0")/../common/lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

umount() {
  [[ $* == "-R $dir" ]] || fail 'unexpected umount arguments'
  calls=$((calls + 1))
  [[ $mode == success ]]
}
mountpoint() {
  [[ $* == "-q $dir" ]] || fail 'unexpected mountpoint arguments'
  [[ $mode != gone ]]
}
sleep() {
  sleeps=$((sleeps + 1))
}
findmnt() {
  [[ $mode != success ]] || fail 'success: unexpected findmnt call'
  case "$*" in
    "-R -n -o TARGET,SOURCE $dir") printf '%s\n' "$dir /dev/test" "$dir/home /dev/home" ;;
    "-R -r -n -o TARGET $dir") printf '%s\n' "$dir" "$dir/home" ;;
    *) fail 'unexpected findmnt arguments' ;;
  esac
}
fuser() {
  [[ $mode != success ]] || fail 'success: unexpected fuser call'
  [[ $* == "-vm $dir" || $* == "-vm $dir/home" ]] || fail 'unexpected fuser arguments'
  echo "holders of $2: test-process" >&2
  return 1
}

for mode in failure success no-fuser gone; do
  (
    calls=0 sleeps=0 status=0 dir=/mnt
    args=()
    if [[ $mode == no-fuser ]]; then
      unset -f fuser
      PATH=$work
      dir=/target
      args=("$dir")
    fi
    unmount_target "${args[@]}" || status=$?
    [[ $calls == 1 ]] || fail "$mode: expected exactly one umount call"
    [[ $sleeps == 0 ]] || fail "$mode: unexpected sleep"
    if [[ $mode == success ]]; then
      [[ $status == 0 ]] || fail 'success: expected status 0'
    else
      [[ $status == 1 ]] || fail "$mode: expected status 1"
    fi
  ) > "$work/output" 2>&1 || { cat "$work/output"; exit 1; }
  output=$(< "$work/output")
  [[ $(grep -c 'Executing: umount -R' <<< "$output") == 1 ]] || fail "$mode: command must be logged once"
  [[ $output != *'Trying again'* ]] || fail "$mode: unexpected retry message"
  if [[ $mode == success ]]; then
    [[ $output != *'[ERROR]'* && $output != *'FAIL:'* ]] || fail 'success: unexpected diagnostics'
  else
    dir=/mnt
    [[ $mode != no-fuser ]] || dir=/target
    [[ $output == *"Still mounted below $dir:"* && $output == *"$dir /dev/test"* && $output == *"$dir/home /dev/home"* ]] ||
      fail "$mode: missing findmnt output"
    if [[ $mode != no-fuser ]]; then
      [[ $output == *'holders of /mnt: test-process'* && $output == *'holders of /mnt/home: test-process'* ]] ||
        fail "$mode: missing fuser output for remaining mounts"
    else
      [[ $output != *'holders of'* ]] || fail 'no-fuser: unexpected fuser output'
    fi
  fi
done
