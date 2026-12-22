#!/bin/bash
# Functions replace lsblk, cat and the block device test.
# shellcheck disable=SC2329
set -euo pipefail
# check_install_disk decides which disk the installer may erase, and
# check_confirmed_disk whether it is still the disk that was confirmed. Feed
# them lsblk answers and disk sequence numbers.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# These block devices exist. lsblk prints $json, or fails without.
is_block_device() {
  [[ $1 == /dev/nvme0n1 || $1 == /dev/nvme0n1p2 || $1 == /dev/sda || $1 == /dev/mapper/dev/nvme0n1 ]]
}
lsblk() {
  [[ $* == '--json --tree -o NAME,TYPE,RO,MOUNTPOINTS /dev/nvme0n1' ]] || fail "unexpected call: lsblk $*"
  [[ -n $json ]] || return 1
  printf '%s\n' "$json"
}
cat() {
  [[ $* == /sys/class/block/nvme0n1/diskseq ]] || fail "unexpected call: cat $*"
  echo "$diskseq"
}

# check NAME accept|reject MESSAGE COMMAND...
check() {
  local name=$1 expected=$2 message=$3 actual=reject output
  shift 3
  if output=$( ("$@") 2>&1); then
    actual=accept
  fi
  [[ $actual == "$expected" ]] || fail "$name: expected $expected, got $actual: $output"
  [[ $output == *"$message"* ]] || fail "$name: missing '$message': $output"
}

part='{"name":"nvme0n1p2","type":"part","ro":false,"mountpoints":[null]}'
# disk_json RO PARTITION...: the lsblk answer for the disk with these children.
disk_json() {
  local ro=$1 children
  shift
  children=$(IFS=,; echo "$*")
  printf '{"blockdevices":[{"name":"nvme0n1","type":"disk","ro":%s,"mountpoints":[null]%s}]}' \
    "$ro" "${children:+,\"children\":[$children]}"
}
busy='is busy, read-only or could not be inspected'

json=$(disk_json false)
check 'blank disk' accept '' check_install_disk /dev/nvme0n1
json=$(disk_json false '{"name":"nvme0n1p1","type":"part","ro":false,"mountpoints":[null]}' "$part")
check 'idle disk with partitions' accept '' check_install_disk /dev/nvme0n1
# util-linux before 2.38 prints 0 and 1 for the read-only flag.
json=$(disk_json 0 "${part/false/0}")
check 'idle disk, numeric flag' accept '' check_install_disk /dev/nvme0n1

json=$(disk_json false "${part/'[null]'/'["/run/archiso/bootmnt"]'}")
check 'mounted partition' reject "$busy" check_install_disk /dev/nvme0n1
json=$(disk_json false "${part/'[null]'/'[null,"/mnt"]'}")
check 'second mount point' reject "$busy" check_install_disk /dev/nvme0n1
json=$(disk_json false "${part/'[null]'/'["[SWAP]"]'}")
check 'active swap' reject "$busy" check_install_disk /dev/nvme0n1
json=$(disk_json false "${part/%\}/,\"children\":[{\"name\":\"cryptlvm\",\"type\":\"crypt\",\"ro\":false,\"mountpoints\":[null]\}]\}}")
check 'open LUKS mapping' reject "$busy" check_install_disk /dev/nvme0n1
json=$(disk_json false "${part/%\}/,\"children\":[{\"name\":\"vg-root\",\"type\":\"lvm\",\"ro\":false,\"mountpoints\":[null]\}]\}}")
check 'active LVM volume' reject "$busy" check_install_disk /dev/nvme0n1
json=$(disk_json true "$part")
check 'read-only disk' reject "$busy" check_install_disk /dev/nvme0n1
json=$(disk_json 1 "$part")
check 'read-only disk, numeric flag' reject "$busy" check_install_disk /dev/nvme0n1
json=$(disk_json false "${part/false/true}")
check 'read-only partition' reject "$busy" check_install_disk /dev/nvme0n1
json='{"blockdevices":[]}'
check 'empty lsblk answer' reject "$busy" check_install_disk /dev/nvme0n1
json=
check 'lsblk fails' reject "$busy" check_install_disk /dev/nvme0n1

# Anything but an existing whole NVMe namespace is refused before lsblk runs.
json=$(disk_json false)
for disk in /dev/sda /dev/nvme0n1p2 /dev/mapper/dev/nvme0n1 /dev/nvme0 /dev/nvme7n1 '/dev/nvme0n1 x' nvme0n1 ''; do
  check "disk '$disk'" reject 'Select a whole NVMe namespace.' check_install_disk "$disk"
done

# The disk sequence number must still be the confirmed one, and the disk idle.
diskseq=42
check 'confirmed disk' accept '' check_confirmed_disk /dev/nvme0n1 42
diskseq=43
check 'another disk at the name' reject 'The disk at /dev/nvme0n1 changed after confirmation.' check_confirmed_disk /dev/nvme0n1 42
diskseq=42
json=$(disk_json false "${part/'[null]'/'["/mnt"]'}")
check 'confirmed disk, now mounted' reject "$busy" check_confirmed_disk /dev/nvme0n1 42

# Late formatting checks run after the installer opened and mounted its volumes.
check 'confirmed disk, installer mappings open' accept '' check_confirmed_disk /dev/nvme0n1 42 identity-only
diskseq=43
check 'changed disk, installer mappings open' reject 'The disk at /dev/nvme0n1 changed after confirmation.' check_confirmed_disk /dev/nvme0n1 42 identity-only
