#!/bin/bash
# Functions replace nvme, sleep and the steps around the erase.
# shellcheck disable=SC2329
set -euo pipefail
# The installer only goes on after a sanitize when the drive's sanitize log
# confirms it. Feed check_nvme_sanitize logs from a stub in place of nvme.
# The plan of an erase is only made for a single namespace on a local
# controller that can do every step, and erase_nvme runs the four steps in
# order, each after a new look at the disk.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# The stub answers like nvme-cli 3 unless OLD_CLI is set. It prints the next
# line of $work/logs as the raw sanitize log: SPROG, SSTAT and CDW10, little
# endian. The last line repeats. The identify commands print the files of
# that name, and a sanitize puts the log of its completion in place, or the
# log in $work/sanitize-result if there is one.
nvme() {
  local log
  printf '%s\n' "$*" >> "$work/calls"
  case "$*" in
    'id version') [[ -z ${OLD_CLI-} ]] ;;
    'id ns-list /dev/nvme0 --all -o json' | 'list-ns /dev/nvme0 --all -o json') cat "$work/ns-list" ;;
    'id ctrl /dev/nvme0 -o json' | 'id-ctrl /dev/nvme0 -o json') cat "$work/id-ctrl" ;;
    'id ns /dev/nvme0n1 -o json' | 'id-ns /dev/nvme0n1 -o json') cat "$work/id-ns" ;;
    'sanitize /dev/nvme0 -a start-crypto-erase' | 'sanitize /dev/nvme0 -a start-block-erase')
      if [[ -e $work/sanitize-result ]]; then
        cat "$work/sanitize-result" > "$work/logs"
      elif [[ $* == *crypto* ]]; then
        printf '%s\n' "$done_crypto" > "$work/logs"
      else
        printf '%s\n' "$done_block" > "$work/logs"
      fi ;;
    'log sanitize /dev/nvme0 --raw-binary' | 'sanitize-log /dev/nvme0 --raw-binary')
      [[ ! -e $work/nvme-fails ]] || return 1
      log=$(head -n 1 "$work/logs")
      if [[ $(wc -l < "$work/logs") -gt 1 ]]; then
        sed -i 1d "$work/logs"
      fi
      # shellcheck disable=SC2059 # The log is a printf format with \x escapes.
      printf "$log" ;;
    *) fail "unexpected nvme call: $*" ;;
  esac
}
sleep() { :; }
SANITIZE_TIMEOUT=3600
# shellcheck source=../common/nvme-erase.sh
source "$common/nvme-erase.sh"

done_crypto='\xff\xff\x01\x00\x04\x00\x00\x00'
done_block='\xff\xff\x01\x00\x02\x00\x00\x00'
running='\x00\x80\x02\x00\x04\x00\x00\x00'

# check ACTION STATUS MESSAGE LOG...
check() {
  local action=$1 expected=$2 message=$3 status=0 output
  shift 3
  printf '%s\n' "$@" > "$work/logs"
  output=$( (check_nvme_sanitize /dev/nvme0 "$action") 2>&1) || status=$?
  [[ $status == "$expected" ]] || fail "$action with $*: status $status, expected $expected: $output"
  [[ $output == *"$message"* ]] || fail "$action with $*: missing '$message': $output"
}

check start-crypto-erase 0 'start-crypto-erase completed on /dev/nvme0.' "$done_crypto"
check start-block-erase 0 'start-block-erase completed on /dev/nvme0.' "$done_block"
# It waits while the sanitize runs.
check start-crypto-erase 0 'Waiting for sanitize on /dev/nvme0... (SPROG=32768, SSTAT=0x0002)' "$running" "$running" "$done_crypto"
# A completed log of another sanitize, or one that is not at the end.
check start-crypto-erase 1 'does not confirm start-crypto-erase' "$done_block"
check start-block-erase 1 'does not confirm start-block-erase' "$done_crypto"
check start-crypto-erase 1 'does not confirm start-crypto-erase' '\x00\x80\x01\x00\x04\x00\x00\x00'
# Failed, never sanitized, and a status the installer does not know.
check start-crypto-erase 1 'Sanitize FAILED on /dev/nvme0 (SSTAT=0x0003).' '\xff\xff\x03\x00\x04\x00\x00\x00'
check start-crypto-erase 1 'Unexpected sanitize status' '\xff\xff\x00\x00\x00\x00\x00\x00'
check start-crypto-erase 1 'Unexpected sanitize status' '\xff\xff\x04\x00\x04\x00\x00\x00'
# The other status bits, such as the count of completed passes, do not hide
# a completion or a failure.
check start-block-erase 0 'start-block-erase completed on /dev/nvme0.' '\xff\xff\x09\x01\x02\x00\x00\x00'
check start-crypto-erase 1 'Sanitize FAILED on /dev/nvme0 (SSTAT=0x000b).' '\xff\xff\x0b\x00\x04\x00\x00\x00'
check start-crypto-erase 1 'Sanitize FAILED on /dev/nvme0 (SSTAT=0x0103).' '\xff\xff\x03\x01\x04\x00\x00\x00'
# A short log, and nvme failing.
check start-crypto-erase 1 'Incomplete sanitize log for /dev/nvme0.' '\xff\xff\x01\x00'
: > "$work/nvme-fails"
check start-crypto-erase 1 'Failed to read sanitize log for /dev/nvme0.' "$done_crypto"
rm "$work/nvme-fails"
# It gives up after the timeout and says that the sanitize may still run.
SANITIZE_TIMEOUT=0
check start-crypto-erase 1 'may still be running after 0s' "$running"
SANITIZE_TIMEOUT=3600
check format 1 'Unknown sanitize action: format' "$done_crypto"

grep -qx 'log sanitize /dev/nvme0 --raw-binary' "$work/calls" || fail 'the nvme-cli 3 command was not used'

# --- the plan of an erase ----------------------------------------------------
# A stand-in for /sys: the namespace nvme0n1 with the ID 1 in the subsystem
# of the PCIe controller nvme0, and a second controller of another subsystem.
# The drive can format with cryptographic erase and do both sanitize actions.
new_drive() {
  rm -rf -- "${work:?}/sys"
  mkdir -p "$work/sys/class/block/nvme0n1/device" "$work/sys/class/nvme/nvme0" "$work/sys/class/nvme/nvme1"
  echo nqn.2026-12.test:one > "$work/sys/class/block/nvme0n1/device/subsysnqn"
  echo 1 > "$work/sys/class/block/nvme0n1/nsid"
  echo nqn.2026-12.test:one > "$work/sys/class/nvme/nvme0/subsysnqn"
  echo pcie > "$work/sys/class/nvme/nvme0/transport"
  echo nqn.2026-12.test:two > "$work/sys/class/nvme/nvme1/subsysnqn"
  echo pcie > "$work/sys/class/nvme/nvme1/transport"
  echo '{"nsid_list":[{"nsid":1}]}' > "$work/ns-list"
  echo '{"oacs":23,"fna":4,"sanicap":1610612739}' > "$work/id-ctrl"
  echo '{"flbas":0,"dps":0}' > "$work/id-ns"
  : > "$work/calls"
}
# plan STATUS TEXT WHAT: read_erase_plan ends with STATUS and prints TEXT,
# after "plan:" the plan it made.
plan() {
  local status=0 output made=
  output=$( (read_erase_plan /dev/nvme0n1 made "$work/sys" && printf 'plan:%s' "$made") 2>&1) || status=$?
  [[ $status == "$1" ]] || fail "$3: status $status, expected $1: $output"
  [[ $output == *"$2"* ]] || fail "$3: missing '$2': $output"
}

new_drive
plan 0 $'plan:/dev/nvme0\t0\t0' 'a drive that can do every step'
diff <(printf '%s\n' 'id ns-list /dev/nvme0 --all -o json' 'id ctrl /dev/nvme0 -o json' 'id ns /dev/nvme0n1 -o json') \
  "$work/calls" > /dev/null || fail "the plan asked the drive other questions: $(< "$work/calls")"
# The plan carries the format of the namespace.
echo '{"flbas":113,"dps":11}' > "$work/id-ns"
plan 0 $'plan:/dev/nvme0\t113\t11' 'a namespace with metadata and protection information'

# The namespace cannot be identified.
new_drive
: > "$work/sys/class/block/nvme0n1/device/subsysnqn"
plan 1 'Cannot identify /dev/nvme0n1.' 'no subsystem name'
new_drive
echo 0 > "$work/sys/class/block/nvme0n1/nsid"
plan 1 'Cannot identify /dev/nvme0n1.' 'namespace ID 0'
# Two controllers of the subsystem, none, and one that is not local.
new_drive
echo nqn.2026-12.test:one > "$work/sys/class/nvme/nvme1/subsysnqn"
plan 1 'Cannot isolate one controller for /dev/nvme0n1.' 'two controllers'
new_drive
echo nqn.2026-12.test:two > "$work/sys/class/nvme/nvme0/subsysnqn"
plan 1 'Cannot isolate one controller for /dev/nvme0n1.' 'no controller'
new_drive
echo tcp > "$work/sys/class/nvme/nvme0/transport"
plan 1 'Refusing subsystem sanitize on a fabric.' 'a controller over TCP'
[[ ! -s $work/calls ]] || fail "a drive on a fabric was asked: $(< "$work/calls")"
# A sanitize would also erase every other namespace of the subsystem.
for list in '[{"nsid":1},{"nsid":2}]' '[{"nsid":2}]' '[]'; do
  new_drive
  echo "{\"nsid_list\":$list}" > "$work/ns-list"
  plan 1 'Cannot verify a single allocated namespace for /dev/nvme0n1.' "the namespaces $list"
done
new_drive
rm "$work/ns-list"
plan 1 'Cannot verify a single allocated namespace for /dev/nvme0n1.' 'no namespace list'
# The drive lacks one of the steps: Format NVM (OACS bit 1), cryptographic
# erase in a format (FNA bit 2), Crypto Erase and Block Erase (SANICAP bits
# 0 and 1).
for caps in '"oacs":21,"fna":4,"sanicap":3' '"oacs":23,"fna":3,"sanicap":3'; do
  new_drive
  echo "{$caps}" > "$work/id-ctrl"
  plan 1 '/dev/nvme0n1 does not support Format NVM with cryptographic erase.' "$caps"
done
for sanicap in 0 1 2 1610612737 1610612738; do
  new_drive
  echo "{\"oacs\":23,\"fna\":4,\"sanicap\":$sanicap}" > "$work/id-ctrl"
  plan 1 '/dev/nvme0n1 must support both Sanitize Crypto Erase and Sanitize Block Erase.' "sanicap $sanicap"
done
# Answers that are no numbers in range.
for caps in '"oacs":23,"fna":4' '"oacs":"23","fna":4,"sanicap":3' '"oacs":23,"fna":4.5,"sanicap":3' \
  '"oacs":-1,"fna":4,"sanicap":3' '"oacs":23,"fna":4,"sanicap":4294967296'; do
  new_drive
  echo "{$caps}" > "$work/id-ctrl"
  plan 1 'Cannot read erase capabilities for /dev/nvme0n1.' "$caps"
done
for geometry in '"flbas":0' '"flbas":256,"dps":0' '"flbas":0,"dps":"0"' '"flbas":0,"dps":256'; do
  new_drive
  echo "{$geometry}" > "$work/id-ns"
  plan 1 'Cannot read the current namespace format for /dev/nvme0n1.' "$geometry"
done

# --- the format itself --------------------------------------------------------
# format_nvme opens the disk, keeps it open and becomes nvme format --force
# with the options it was given. A program stands in for nvme here, and a
# file for the disk.
grep -Fxq '    claim = os.open(disk, os.O_RDONLY | os.O_EXCL)' <<< "$(declare -f format_nvme)" ||
  fail 'format_nvme does not open the disk exclusively'
mkdir "$work/bin"
cat > "$work/bin/nvme" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" > "$FORMAT_CALL"
for fd in /proc/$$/fd/*; do
  [[ $(readlink "$fd") != "$2" ]] || echo "open: $2" >> "$FORMAT_CALL"
done
STUB
chmod +x "$work/bin/nvme"
: > "$work/disk"
(PATH="$work/bin:$PATH" FORMAT_CALL="$work/format-call" format_nvme "$work/disk" --ses=2 --lbaf=1) ||
  fail 'format_nvme failed on a disk it can open'
diff <(printf '%s\n' "format $work/disk --force --ses=2 --lbaf=1" "open: $work/disk") "$work/format-call" > /dev/null ||
  fail "unexpected nvme format, or the disk was not kept open: $(< "$work/format-call")"
rm "$work/format-call"
status=0
# shellcheck disable=SC2218 # The function of nvme-erase.sh. Its stand-in comes later.
output=$( (PATH="$work/bin:$PATH" FORMAT_CALL="$work/format-call" format_nvme "$work/no-such-disk" --ses=2) 2>&1) || status=$?
[[ $status == 1 && $output == "Cannot exclusively open $work/no-such-disk: "* ]] ||
  fail "a disk that cannot be opened: status $status: $output"
[[ ! -e $work/format-call ]] || fail 'nvme format ran on a disk that could not be opened'

# --- the four steps of an erase ----------------------------------------------
# The steps around the drive are replaced: the look at the disk and its plan
# before each step, the format itself and udevadm. The plan read back is the
# content of $work/plan-now, from the read with the number in
# $work/plan-changes-at on that of $work/plan-later.
check_confirmed_disk() {
  echo "check $*" >> "$work/calls"
  [[ $(grep -c '^check ' "$work/calls") != "$(cat "$work/disk-changes-at" 2> /dev/null)" ]] ||
    die "The disk at $1 changed after confirmation."
}
# shellcheck disable=SC2034 # reply is a nameref to the caller's variable.
read_erase_plan() {
  local -n reply=$2
  echo "plan $1" >> "$work/calls"
  if [[ $(grep -c '^plan ' "$work/calls") -ge $(cat "$work/plan-changes-at" 2> /dev/null || echo 99) ]]; then
    reply=$(< "$work/plan-later")
  else
    reply=$(< "$work/plan-now")
  fi
}
format_nvme() { echo "format $*" >> "$work/calls"; }
udevadm() { echo "udevadm $*" >> "$work/calls"; }
# erase STATUS TEXT WHAT [PLAN]
erase() {
  local status=0 output
  : > "$work/calls"
  printf '%s' "${4:-$'/dev/nvme0\t113\t11'}" > "$work/plan-now"
  output=$( (erase_nvme /dev/nvme0n1 77 "$(< "$work/plan-now")") 2>&1) || status=$?
  [[ $status == "$1" ]] || fail "$3: status $status, expected $1: $output"
  [[ $output == *"$2"* ]] || fail "$3: missing '$2': $output"
}
before_step=('check /dev/nvme0n1 77' 'plan /dev/nvme0n1')
format=('format /dev/nvme0n1 --ses=2 --lbaf=49 --ms=1 --pi=3 --pil=1' 'udevadm settle')
crypto=('sanitize /dev/nvme0 -a start-crypto-erase' 'log sanitize /dev/nvme0 --raw-binary')
block=('sanitize /dev/nvme0 -a start-block-erase' 'log sanitize /dev/nvme0 --raw-binary')
# calls WHAT LINE...: the steps that ran.
calls() {
  diff <(printf '%s\n' "${@:2}") "$work/calls" > /dev/null ||
    fail "$1: unexpected steps: $(tr '\n' ';' < "$work/calls")"
}

# Format with cryptographic erase, Crypto Erase, Block Erase and a second
# format, each after a new look at the disk and its plan. The formats keep
# the LBA format (FLBAS bits 6:5 and 3:0), the metadata placement (bit 4) and
# the protection information (DPS bits 2:0 and 3).
erase 0 'start-block-erase completed on /dev/nvme0.' 'a complete erase'
calls 'a complete erase' "${before_step[@]}" "${format[@]}" "${before_step[@]}" "${crypto[@]}" \
  "${before_step[@]}" "${block[@]}" "${before_step[@]}" "${format[@]}"
erase 0 'start-block-erase completed on /dev/nvme0.' 'a plain namespace' $'/dev/nvme0\t0\t0'
grep -qx 'format /dev/nvme0n1 --ses=2 --lbaf=0 --ms=0 --pi=0 --pil=0' "$work/calls" ||
  fail "a plain namespace: unexpected format: $(grep '^format' "$work/calls")"
erase 0 'start-block-erase completed on /dev/nvme0.' 'LBA format 15 with protection type 1' $'/dev/nvme0\t15\t1'
grep -qx 'format /dev/nvme0n1 --ses=2 --lbaf=15 --ms=0 --pi=1 --pil=0' "$work/calls" ||
  fail "LBA format 15: unexpected format: $(grep '^format' "$work/calls")"
erase 0 'start-block-erase completed on /dev/nvme0.' 'metadata at the end of the block, protection type 4' $'/dev/nvme0\t16\t12'
grep -qx 'format /dev/nvme0n1 --ses=2 --lbaf=0 --ms=1 --pi=4 --pil=1' "$work/calls" ||
  fail "metadata and protection type 4: unexpected format: $(grep '^format' "$work/calls")"

# The plan read before the Crypto Erase differs from the confirmed one.
printf '/dev/nvme1\t113\t11' > "$work/plan-later"
echo 2 > "$work/plan-changes-at"
erase 1 'The confirmed erase plan changed for /dev/nvme0n1.' 'a changed plan'
calls 'a changed plan' "${before_step[@]}" "${format[@]}" "${before_step[@]}"
rm "$work/plan-changes-at"
# Another disk is at the path before the Block Erase.
echo 3 > "$work/disk-changes-at"
erase 1 'The disk at /dev/nvme0n1 changed after confirmation.' 'a changed disk'
calls 'a changed disk' "${before_step[@]}" "${format[@]}" "${before_step[@]}" "${crypto[@]}" 'check /dev/nvme0n1 77'
rm "$work/disk-changes-at"
# The log does not confirm the Crypto Erase: no Block Erase, no second format.
printf '%s\n' '\xff\xff\x03\x00\x04\x00\x00\x00' > "$work/sanitize-result"
erase 1 'Sanitize FAILED on /dev/nvme0' 'a failed Crypto Erase'
calls 'a failed Crypto Erase' "${before_step[@]}" "${format[@]}" "${before_step[@]}" "${crypto[@]}"
rm "$work/sanitize-result"

# --- the older command names -------------------------------------------------
# nvme-cli before version 3 has the older command names.
: > "$work/calls"
OLD_CLI=1
# shellcheck source=../common/nvme-erase.sh
source "$common/nvme-erase.sh"
check start-block-erase 0 'start-block-erase completed on /dev/nvme0.' "$done_block"
grep -qx 'sanitize-log /dev/nvme0 --raw-binary' "$work/calls" || fail 'the older nvme-cli command was not used'
new_drive
plan 0 $'plan:/dev/nvme0\t0\t0' 'the older nvme-cli'
diff <(printf '%s\n' 'list-ns /dev/nvme0 --all -o json' 'id-ctrl /dev/nvme0 -o json' 'id-ns /dev/nvme0n1 -o json') \
  "$work/calls" > /dev/null || fail "the older command names were not used: $(< "$work/calls")"
