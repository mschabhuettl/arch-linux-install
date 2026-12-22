#!/bin/bash
# The extracted password steps call the passwd stub.
# shellcheck disable=SC2329
set -euo pipefail
# Either password failure must stop the script without another call.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# Read just the two password steps, never run the installer.
steps=$(sed -n '/^verbose "Setting root password\."/,/^$/p;
  /^verbose "Setting password for /,/^$/p' "$common/01-post-chroot.sh")
USERNAME=testuser
passwd() {
  [[ $# == 0 || ( $# == 1 && ( $1 == root || $1 == "$USERNAME" ) ) ]] ||
    fail 'unexpected passwd arguments'
  local account=${1:-root}
  echo "$account" >> "$work/calls"
  [[ $account != "$failed_account" ]] || return "$failure"
}

for failed_account in root testuser none; do
  for failure in 10 1 127; do
    : > "$work/calls"
    set +e
    output=$(set -e; eval "$steps"; echo reached-end)
    status=$?
    set -e
    expected_calls=$'root\ntestuser'
    [[ $failed_account != root ]] || expected_calls=root
    [[ $(< "$work/calls") == "$expected_calls" ]] ||
      fail "$failed_account status $failure: unexpected passwd calls"
    if [[ $failed_account == none ]]; then
      [[ $status == 0 && $output == *reached-end* ]] || fail 'successful passwords stopped the script'
    else
      [[ $status == 1 && $output != *reached-end* ]] ||
        fail "$failed_account status $failure: failed passwd did not stop the script"
      command=passwd
      [[ $failed_account == root ]] || command+=" $USERNAME"
      [[ $output == *"Command failed -> $command"* ]] || fail 'missing passwd failure message from run'
    fi
    [[ $output == *'Executing: passwd'* ]] || fail 'root passwd did not go through run'
    if [[ $failed_account != root ]]; then
      [[ $output == *"Executing: passwd $USERNAME"* ]] || fail 'user passwd did not go through run'
    fi
  done
done
