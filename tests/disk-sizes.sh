#!/bin/bash
# Only extracted capacity checks run, with lsblk replaced by a size fixture.
# shellcheck disable=SC2034,SC2329
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../common/lib.sh
source "$repo/common/lib.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

system_check=$(sed -n '/^system_bytes=/,/^$/p' "$repo/common/00-pre-chroot.sh")
games_check=$(sed -n '/^  games_min_bytes=/,/^  disks+=/p' "$repo/common/00-pre-chroot.sh" | sed '$d')
[[ -n $system_check ]] || fail 'missing system capacity check'
[[ -n $games_check ]] || fail 'missing games capacity check'
lsblk() {
  [[ $* == "-bdn -o SIZE $TARGET_DISK" || $* == "-bdn -o SIZE $GAMES_DISK" ]] ||
    fail "unexpected lsblk call: $*"
  if [[ $4 == "$TARGET_DISK" ]]; then
    echo "$system_disk_bytes"
  else
    echo "$games_disk_bytes"
  fi
}
TARGET_DISK=/dev/nvme0n1 GAMES_DISK=/dev/nvme1n1

for host in pc nb nb-nee; do
  (
    # shellcheck source=../common/defaults.env
    source "$repo/common/defaults.env"
    # shellcheck source=/dev/null
    source "$repo/hosts/$host.env"
    [[ ${HOME_MIN_SIZE:-} == 16G ]] || fail "$host: HOME_MIN_SIZE is not 16G"
    case $host in
      pc) expected=$(( (512 + 256 + 16)*1024**3 + 1344*1024**2 )) ;;
      nb) expected=$(( (512 + 64 + 16)*1024**3 + 1344*1024**2 )) ;;
      nb-nee) expected=$(( (512 + 32 + 16)*1024**3 + 1344*1024**2 )) ;;
    esac
    actual=$(min_system_bytes "$ROOT_SIZE" "$SWAP_SIZE" "$HOME_MIN_SIZE")
    [[ $actual == "$expected" ]] || fail "$host: minimum is $actual, expected $expected including home"
    for system_disk_bytes in "$((expected - 1))" "$expected" "$((expected + 1))"; do
      status=0
      output=$( (eval "$system_check") 2>&1) || status=$?
      if (( system_disk_bytes > expected )); then
        [[ $status == 0 ]] || fail "$host: one byte above the minimum was refused: $output"
      else
        [[ $status == 1 ]] || fail "$host: a disk at or below the minimum was accepted"
        [[ $output == *"$TARGET_DISK has $(numfmt --to=iec "$system_disk_bytes"); needs more than $(numfmt --to=iec "$expected")"* ]] ||
          fail "$host: capacity error does not state actual and required sizes: $output"
      fi
    done
  )
done
# Non-default units and home sizes must also contribute to the total.
[[ $(min_system_bytes 1T 512M 20G) == $((1024**4 + (512 + 20*1024 + 1344)*1024**2)) ]] ||
  fail 'minimum ignores supplied sizes or units'

system_disk_bytes=$((1024**4))
for games_disk_bytes in $((1024**3 - 1)) $((1024**3)) $((1024**3 + 1)); do
  status=0
  output=$( (eval "$games_check") 2>&1) || status=$?
  if (( games_disk_bytes < 1024**3 )); then
    [[ $status == 1 && $output == *"Games disk $GAMES_DISK needs at least 1 GiB."* ]] ||
      fail 'games disk below 1 GiB was accepted or its error omits the disk and minimum'
  else
    [[ $status == 0 ]] || fail "games disk of at least 1 GiB was refused: $output"
  fi
done

# A failed or invalid conversion must not produce a usable minimum, even
# when the caller captures the function output with errexit disabled.
for bad_size in 30G 2G 16G; do
  for conversion in failure partial empty zero text; do
    numfmt() {
      if [[ $1 == --from=iec && $2 == "$bad_size" ]]; then
        case $conversion in
          failure) return 1 ;;
          partial) echo 1; return 1 ;;
          empty) return 0 ;;
          zero) echo 0 ;;
          text) echo invalid ;;
        esac
      else
        command numfmt "$@"
      fi
    }
    status=0
    output=$(min_system_bytes 30G 2G 16G) || status=$?
    [[ $status != 0 && -z $output ]] || fail "$bad_size: $conversion conversion accepted or printed a minimum"
    status=0
    output=$( (ROOT_SIZE=30G SWAP_SIZE=2G HOME_MIN_SIZE=16G; eval "$system_check") 2>&1) || status=$?
    [[ $status != 0 && $output == *'Cannot calculate the minimum system disk size.'* ]] ||
      fail "$bad_size: caller continued after $conversion conversion"
  done
done
unset -f numfmt

# The caller also checks the helper's status and rejects empty or invalid output.
for result in failure empty text zero; do
  status=0
  output=$(
    min_system_bytes() {
      case $result in
        failure) echo 1; return 1 ;;
        empty) return 0 ;;
        text) echo invalid ;;
        zero) echo 0 ;;
      esac
    }
    ROOT_SIZE=30G SWAP_SIZE=2G HOME_MIN_SIZE=16G
    eval "$system_check"
  ) || status=$?
  [[ $status != 0 && $output == *'system disk size.'* ]] || fail "caller accepted $result minimum"
done

# Read only the VM defaults. Never start the VM script.
grep -Fxq '#   DISK_SIZE=60G GAMES_SIZE=4G   sizes of the image files (games: pc only)' "$repo/tests/vm/install.sh" ||
  fail 'VM disk size documentation is not 60G'
# shellcheck disable=SC2016
grep -Fxq 'DISK_SIZE=${DISK_SIZE:-60G} GAMES_SIZE=${GAMES_SIZE:-4G}' "$repo/tests/vm/install.sh" ||
  fail 'VM disk size default is not 60G'
(( $(numfmt --from=iec 60G) > $(min_system_bytes 30G 2G 16G) )) ||
  fail 'VM disk default cannot hold root, swap and home'
