#!/bin/bash
# Stubs replace helpers that the tested functions call.
# shellcheck disable=SC2329,SC2016
set -euo pipefail
# Check the crypttab and fstab lines of the desktop's games disk, which must
# not stop the boot when the disk is missing, and the disk role check.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
# shellcheck source=../common/games-drive.sh
source "$common/games-drive.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
# shellcheck source=lib/blocks.sh
source "$(dirname "$0")/lib/blocks.sh"

uuid=62e68706-756f-4e88-af68-25733d76e178
[[ $(games_crypttab_line "$uuid") == "cryptgames UUID=$uuid /etc/luks-keys/cryptgames.key luks,headless=yes,nofail,x-systemd.device-timeout=10s" ]] ||
  fail "unexpected crypttab line: $(games_crypttab_line "$uuid")"

# An fstab as 00-pre-chroot.sh has it after genfstab and its own edits.
fstab="$work/fstab"
printf '%s\n' \
  $'UUID=b3bd48d9-0a25-4e13-9656-c599ab7bb2bd\t/         \text4      \trw,noatime\t0 1' \
  $'UUID=CCE1-E73F      \t/boot     \tvfat      \trw,noatime,fmask=0137,dmask=0027,codepage=437,iocharset=ascii,shortname=mixed,utf8,errors=remount-ro\t0 2' \
  $'UUID=11111111-0a25-4e13-9656-c599ab7bb2bd\t/home     \text4      \trw,noatime\t0 2' \
  $'UUID=2c96f615-b3a0-4fe4-b198-83bd2ace0cd7\t/data/games\text4      \trw,noatime\t0 2' \
  $'UUID=33333333-0a25-4e13-9656-c599ab7bb2bd\tnone\tswap\tdefaults\t0 0' > "$fstab"
chmod 640 "$fstab"
cp "$fstab" "$work/before"
set_games_fstab_options "$fstab"
[[ $(grep -c . "$fstab") == 5 ]] || fail 'the number of fstab lines changed'
diff <(grep -v /data/games "$work/before") <(grep -v /data/games "$fstab") || fail 'another fstab line changed'
read -r device target type options dump pass < <(grep /data/games "$fstab")
[[ "$device $target $type $dump $pass" == 'UUID=2c96f615-b3a0-4fe4-b198-83bd2ace0cd7 /data/games ext4 0 2' ]] ||
  fail "unexpected games line: $(grep /data/games "$fstab")"
[[ $options == rw,noatime,nofail,x-systemd.device-timeout=30s ]] || fail "unexpected games mount options: $options"
[[ $(stat -c %a "$fstab") == 640 ]] || fail 'the mode of the fstab changed'

# Without a games line, or with two, there is nothing safe to edit.
grep -v /data/games "$work/before" > "$fstab"
cp "$fstab" "$work/none"
if (set_games_fstab_options "$fstab") > /dev/null 2>&1; then
  fail 'an fstab without the games disk was accepted'
fi
cmp -s "$fstab" "$work/none" || fail 'a rejected fstab was changed'
{ cat "$work/before"; grep /data/games "$work/before"; } > "$fstab"
if (set_games_fstab_options "$fstab") > /dev/null 2>&1; then
  fail 'an fstab with two games lines was accepted'
fi
# A commented line does not count.
{ cat "$work/before"; echo '#UUID=old /data/games ext4 rw 0 2'; } > "$fstab"
set_games_fstab_options "$fstab"
grep -Fxq '#UUID=old /data/games ext4 rw 0 2' "$fstab" || fail 'a comment was changed'

# The installer writes both lines with these helpers, and prepares the bare
# mount point so that nothing can be written there without the disk.
# line_in FILE TEXT WHAT: the number of the only line that equals TEXT.
line_in() {
  local lines
  lines=$(grep -n -x -F -- "$2" "$1" | cut -d: -f1)
  [[ $lines =~ ^[0-9]+$ ]] || fail "$3"
  echo "$lines"
}
at=$(line_in "$common/games-drive.sh" '  { echo; games_crypttab_line "$luks_uuid"; } >> /mnt/etc/crypttab' \
  'create_games_drive does not write the crypttab line')
top_level "$common/games-drive.sh" "$at" 'the crypttab line'
at=$(line_in "$common/00-pre-chroot.sh" '  set_games_fstab_options /mnt/etc/fstab' '00-pre-chroot.sh does not set the fstab options')
inside_block "$common/00-pre-chroot.sh" "$at" 'the fstab options' 'if [[ "$HOST" == pc ]]; then'
immutable=$(line_in "$common/games-drive.sh" '  run chattr +i /mnt/data/games' 'the bare mount point is not made immutable')
top_level "$common/games-drive.sh" "$immutable" 'chattr +i'
mounted=$(line_in "$common/games-drive.sh" '  run mount /dev/mapper/cryptgames /mnt/data/games' 'the games volume is not mounted')
top_level "$common/games-drive.sh" "$mounted" 'the mount of the games volume'
(( immutable < mounted )) || fail 'the mount point is made immutable after the mount'

# The desktop installer creates the games volume before setting its fstab options.
created=$(line_in "$common/00-pre-chroot.sh" '  create_games_drive "$GAMES_DISK" "$TARGET_DISK" "${seq[$GAMES_DISK]}"' \
  '00-pre-chroot.sh does not create the games volume')
inside_block "$common/00-pre-chroot.sh" "$created" 'the games volume creation' 'if [[ "$HOST" == pc ]]; then'
(( created < at )) || fail 'the games volume is created after its fstab options are set'

# Creating the volume needs a mounted /mnt and a block device. Read the
# commands here: the disk and key checks precede key creation and formatting.
previous=$(grep -n -m1 -F '  check_confirmed_disk "$disk" "$expected_seq"' "$common/games-drive.sh" | cut -d: -f1)
[[ -n $previous ]] || fail 'the initial games disk recheck is missing'
top_level "$common/games-drive.sh" "$previous" 'the initial games disk recheck'
for text in \
  '  [[ ! -e "$key" && ! -L "$key" ]] || die "The target root already contains a games key."' \
  '  run install -d -m 0700 /mnt/etc/luks-keys /mnt/root/luks-backups' \
  '  (umask 077; run dd if=/dev/urandom of="$key" bs=64 count=1 iflag=fullblock conv=excl status=none)' \
  '  run chmod 0400 "$key"' \
  '  run cryptsetup luksFormat --type luks2 --batch-mode --key-file "$key" "$part"'; do
  at=$(line_in "$common/games-drive.sh" "$text" "create_games_drive is missing: $text")
  top_level "$common/games-drive.sh" "$at" "'$text'"
  (( previous < at && at < mounted )) || fail "the games disk setup is out of order: $text"
  previous=$at
done
# Every later destructive group gets its own identity check.
for command in '  run cryptsetup luksFormat ' '  run mkfs.ext4 -F '; do
  at=$(grep -n -m1 -F "$command" "$common/games-drive.sh" | cut -d: -f1) ||
    fail "missing games command: $command"
  expected='  check_confirmed_disk "$disk" "$expected_seq"'
  [[ $command != '  run mkfs.ext4 -F ' ]] || expected+=' identity-only'
  [[ $(sed -n "$((at - 1))p" "$common/games-drive.sh") == "$expected" ]] ||
    fail "missing games disk recheck directly before $command"
  top_level "$common/games-drive.sh" "$((at - 1))" "the recheck before $command"
done
# Set the installed games group's access only after mounting the filesystem.
previous=$mounted
# shellcheck disable=SC1003 # The lines as they stand in the script.
for text in \
  '  run arch-chroot /mnt chown root:games /data/games' \
  '  run arch-chroot /mnt chmod 2770 /data/games' \
  '  run arch-chroot /mnt setfacl -m g:games:rwx,m::rwx,o::---,d:u::rwx,d:g::rwx,d:g:games:rwx,d:m::rwx,d:o::--- \' \
  '    /data/games'; do
  at=$(line_in "$common/games-drive.sh" "$text" "create_games_drive is missing: $text")
  top_level "$common/games-drive.sh" "$at" "'$text'"
  (( previous < at )) || fail "the games disk permissions are set out of order: $text"
  previous=$at
done

# The games disk must be another disk than the system disk, and it passes
# the same check as the system disk.
check_install_disk() { echo "$1" >> "$work/checked"; }
touch "$work/disk-a" "$work/disk-b"
ln -s disk-a "$work/alias-a"
(check_games_disk "$work/disk-b" "$work/disk-a") || fail 'two different disks were rejected'
[[ $(cat "$work/checked" 2> /dev/null) == "$work/disk-b" ]] || fail 'the games disk did not pass the check of an installation disk'
if (check_install_disk() { exit 1; }; check_games_disk "$work/disk-b" "$work/disk-a") > /dev/null 2>&1; then
  fail 'a games disk that fails the check of an installation disk was accepted'
fi
for same in disk-a alias-a; do
  if (check_games_disk "$work/$same" "$work/disk-a") > /dev/null 2>&1; then
    fail "the system disk was accepted as games disk ($same)"
  fi
done
