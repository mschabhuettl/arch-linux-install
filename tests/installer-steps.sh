#!/bin/bash
# The patterns are lines of the scripts, which contain variables and
# backslashes. The command line of the script reads the three variables.
# shellcheck disable=SC2016,SC1003,SC2034
set -euo pipefail
# Steps of the two installer scripts that no function carries and that an
# edit could drop unnoticed: the checks and the confirmation before the
# erase, the LUKS header backups, the swap filter of the fstab, the kernel
# command line and the firmware boot entries. The scripts cannot run here, so
# this reads them.

common="$(cd "$(dirname "$0")/../common" && pwd)"
pre="$common/00-pre-chroot.sh"
post="$common/01-post-chroot.sh"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
# shellcheck source=lib/blocks.sh
source "$(dirname "$0")/lib/blocks.sh"

# Every ext4 format must suppress signature prompts on the new devices.
formats=$(grep -hE '^[[:space:]]*(run )?mkfs\.ext4([[:space:]]|$)' "$common"/*.sh) || formats=
[[ -n $formats && $(wc -l <<< "$formats") == 3 ]] || fail 'expected exactly three mkfs.ext4 calls'
while IFS= read -r format; do
  [[ $format =~ ^[[:space:]]*(run[[:space:]])?mkfs\.ext4[[:space:]]+-F[[:space:]] ]] ||
    fail "mkfs.ext4 must have -F as its first option: $format"
done <<< "$formats"

# The line number of the only line of a script that equals TEXT.
line_of() {
  local lines
  lines=$(grep -n -x -F -- "$2" "$1" | cut -d: -f1) || lines=
  [[ $lines =~ ^[0-9]+$ ]] || fail "${1##*/}: expected exactly one line '$2'"
  echo "$lines"
}

# The first line of a script that matches the pattern.
first_match() {
  local line
  line=$(grep -n -m1 -E -- "$2" "$1" | cut -d: -f1) || line=
  [[ -n $line ]] || fail "${1##*/}: no line matches '$2'"
  echo "$line"
}

# Each selected disk is checked right after it is read.
system_read=$(line_of "$pre" 'read -r -p "System NVMe namespace: " TARGET_DISK')
(( $(line_of "$pre" 'check_install_disk "$TARGET_DISK"') == system_read + 1 )) ||
  fail 'the system disk is not checked right after the prompt'
top_level "$pre" "$system_read" 'the prompt for the system disk'
games_read=$(line_of "$pre" '  read -r -p "Separate games NVMe namespace: " GAMES_DISK')
(( $(line_of "$pre" '  check_games_disk "$GAMES_DISK" "$TARGET_DISK"') == games_read + 1 )) ||
  fail 'the games disk is not checked right after the prompt'
inside_block "$pre" "$games_read" 'the prompt for the games disk' 'if [[ "$HOST" == pc ]]; then'

# Nothing is erased, partitioned, formatted or encrypted before the word
# ERASE is typed.
confirm_read=$(line_of "$pre" 'read -r -p "Type ERASE to confirm this plan: " confirm')
(( $(line_of "$pre" '[[ "$confirm" == ERASE ]] || die "Aborted by user."') == confirm_read + 1 )) ||
  fail 'the answer to the ERASE prompt is not checked right after it'
top_level "$pre" "$confirm_read" 'the ERASE prompt'
(( games_read < confirm_read )) || fail 'the disks are selected after the confirmation'
first_change=$(first_match "$pre" '^ *((run )?(erase_nvme|sgdisk|wipefs|cryptsetup luksFormat|pvcreate|create_games_drive)|run (mkfs\.[^[:space:]]+|mkswap|vgcreate|lvcreate)) ')
(( confirm_read < first_change )) || fail "line $first_change changes a disk before the confirmation"

# Mounts, the mapper name and the volume group must be free before erasing.
for text in \
  'mounts=$(findmnt -rn -o TARGET)' \
  '[[ ! -e /dev/mapper/cryptlvm ]] || die "The cryptlvm mapping is already in use."' \
  'volume_groups=$(vgs --noheadings -o vg_name)'; do
  at=$(line_of "$pre" "$text")
  top_level "$pre" "$at" "'$text'"
  (( at < confirm_read )) || fail "the name check runs after confirmation: $text"
done
at=$(line_of "$pre" '  die "Unmount filesystems at or below /mnt before starting the installer."')
inside_block "$pre" "$at" 'the mount check' 'if grep -Eq '\''^/mnt(/|$)'\'' <<< "$mounts"; then'
at=$(line_of "$pre" '  die "Volume group $VG_NAME already exists on the live system."')
inside_block "$pre" "$at" 'the volume group check' 'if awk -v name="$VG_NAME" '\''$1 == name { found=1 } END { exit !found }'\'' <<< "$volume_groups"; then'

# Recheck every confirmed disk before any erase, and the system disk again
# before partitioning. A skipped hardware erase still gets a new layout.
checked=$(line_of "$pre" '  check_confirmed_disk "$disk" "${seq[$disk]}"')
inside_block "$pre" "$checked" 'the confirmed disk check' 'for disk in "${disks[@]}"; do'
erased=$(line_of "$pre" '    erase_nvme "$disk" "${seq[$disk]}" "${erase_plan[$disk]}"')
inside_block "$pre" "$erased" 'the hardware erase' $'for disk in "${disks[@]}"; do\nif [[ "${erase_plan[$disk]}" != skip ]]; then'
rechecked=$(first_match "$pre" '^check_confirmed_disk "\$TARGET_DISK" ')
top_level "$pre" "$rechecked" 'the system disk recheck'
partitioned=$(line_of "$pre" 'run sgdisk -o "$TARGET_DISK"')
(( confirm_read < checked && checked < erased && erased < rechecked && rechecked < partitioned )) ||
  fail 'the disk rechecks, erase and partitioning are out of order'

# Swap on every disk must be off after consent and before the first recheck.
swapoff=$(line_of "$pre" 'run swapoff -a')
swaplist=$(line_of "$pre" 'active_swap=$(swapon --noheadings --show=NAME) || die "Cannot list active swap."')
swapcheck=$(line_of "$pre" '[[ -z $active_swap ]] || die "Swap is still active after swapoff -a."')
top_level "$pre" "$swapoff" 'swapoff'
top_level "$pre" "$swaplist" 'the swap listing'
top_level "$pre" "$swapcheck" 'the active swap check'
(( confirm_read + 1 < swapoff && swaplist == swapoff + 1 && swapcheck == swaplist + 1 && swapcheck < checked )) ||
  fail 'swap is not disabled and checked between confirmation and the first disk recheck'
grep -q 'blkid swapoff swapon$' "$pre" || fail 'the swap commands are not required before confirmation'
# Execute only the swap check, with swapon replaced, never the installer.
# shellcheck disable=SC2329 # The extracted check calls these stubs.
for active in '' /dev/sda2 failure; do
  status=0
  output=$(
    swapon() {
      [[ $* == '--noheadings --show=NAME' ]] || exit 2
      [[ $active != failure ]] || return 1
      printf '%s' "$active"
    }
    die() { echo "$1"; exit 1; }
    eval "$(sed -n "${swaplist},${swapcheck}p" "$pre")"
  ) || status=$?
  if [[ $active == failure ]]; then
    [[ $status == 1 && $output == 'Cannot list active swap.' ]] || fail 'failed swap listing was accepted'
  elif [[ -z $active ]]; then
    [[ $status == 0 ]] || fail 'no active swap was rejected'
  else
    [[ $status == 1 && $output == 'Swap is still active after swapoff -a.' ]] ||
      fail 'active foreign swap was accepted'
  fi
done

# Prompts and open mappings must not hide a disk replacement before formatting.
for command in 'run cryptsetup luksFormat ' 'run mkfs.fat '; do
  at=$(first_match "$pre" "^$command")
  expected='check_confirmed_disk "$TARGET_DISK" "${seq[$TARGET_DISK]}"'
  [[ $command != 'run mkfs.fat ' ]] || expected+=' identity-only'
  [[ $(sed -n "$((at - 1))p" "$pre") == "$expected" ]] ||
    fail "missing system disk recheck directly before $command"
  top_level "$pre" "$((at - 1))" "the recheck before $command"
done

# Both capacity checks run before consent, with the games check only for pc.
at=$(line_of "$pre" 'min_bytes=$(min_system_bytes "$ROOT_SIZE" "$SWAP_SIZE" "$HOME_MIN_SIZE") || die "Cannot calculate the minimum system disk size."')
top_level "$pre" "$at" 'the system capacity calculation'
(( system_read < at && at < confirm_read )) || fail 'the system capacity is calculated after confirmation'
at=$(first_match "$pre" '^\(\( system_bytes > min_bytes \)\)')
top_level "$pre" "$at" 'the system capacity check'
(( at < confirm_read )) || fail 'the system capacity is checked after confirmation'
at=$(first_match "$pre" '^  \(\( games_bytes >= games_min_bytes \)\)')
inside_block "$pre" "$at" 'the games capacity check' 'if [[ "$HOST" == pc ]]; then'
(( games_read < at && at < confirm_read )) || fail 'the games capacity is checked after confirmation'

# The header of each LUKS volume is saved.
backup=$(line_of "$pre" '(umask 077; run cryptsetup luksHeaderBackup "${TARGET_DISK}p3" \')
top_level "$pre" "$backup" 'the header backup of the system disk'
backup=$(line_of "$common/games-drive.sh" '  (umask 077; run cryptsetup luksHeaderBackup "$part" \')
top_level "$common/games-drive.sh" "$backup" 'the header backup of the games disk'

# The console layout is set before the first passphrase prompt and on boot.
keymap=$(line_of "$pre" 'run loadkeys "$KEYMAP"')
top_level "$pre" "$keymap" 'the live console layout'
(( keymap < $(first_match "$pre" '^run cryptsetup luksFormat ') )) ||
  fail 'the console layout is set after the first passphrase prompt'
at=$(line_of "$post" 'echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf')
top_level "$post" "$at" 'the installed console layout'

# localed reads the greeter layout from this file, independently of vconsole.
keyboard=$(line_of "$post" 'run install -d -m 755 /etc/X11/xorg.conf.d')
top_level "$post" "$keyboard" 'the greeter keyboard directory'
(( keyboard == at + 1 )) || fail 'the greeter keyboard setup does not follow vconsole.conf'
expected='cat > /etc/X11/xorg.conf.d/00-keyboard.conf <<EOF
Section "InputClass"
        Identifier "system-keyboard"
        MatchIsKeyboard "on"
        Option "XkbLayout" "$X11_LAYOUT"
        Option "XkbModel" "pc105"
        Option "XkbVariant" "$X11_VARIANT"
EndSection
EOF
run chmod 644 /etc/X11/xorg.conf.d/00-keyboard.conf'
[[ $(sed -n "$((keyboard + 1)),$((keyboard + 10))p" "$post") == "$expected" ]] ||
  fail 'the greeter keyboard file content or mode is incorrect'
if grep -n 'XKBLAYOUT' "$post"; then
  fail 'the X11 layout must not change the vconsole input path'
fi

# Password failures stop the installation for both accounts.
for text in 'run passwd' 'run passwd "$USERNAME"'; do
  at=$(line_of "$post" "$text")
  top_level "$post" "$at" "'$text'"
done

# pacstrap copies the mirrorlist already refreshed on the live ISO.
if grep -n -E '^[[:space:]]*(run )?reflector --save' "$post"; then
  fail 'the chroot refreshes the mirrorlist again'
fi
mirrors=$(first_match "$pre" '^run reflector --save ')
top_level "$pre" "$mirrors" 'the live mirror refresh'
(( mirrors < $(first_match "$pre" '^run pacstrap ') )) ||
  fail 'the live mirrorlist is refreshed after pacstrap'

# genfstab also lists the swap of other disks of the live system. The filter
# of the script drops every swap line and keeps the rest.
filter=$(sed -n "s/^genfstab -U \/mnt | awk '\(.*\)' > \/mnt\/etc\/fstab\$/\1/p" "$pre")
[[ -n $filter ]] || fail 'the fstab filter was not found'
filtered=$(awk "$filter" <<'EOF'
# /dev/mapper/vg-root
UUID=aaaa	/         	ext4      	rw,relatime	0 1

UUID=bbbb	/boot     	vfat      	rw,relatime	0 2
# /dev/sda2
UUID=cccc	none      	swap      	defaults  	0 0
UUID=dddd	/home     	ext4      	rw,relatime	0 2
EOF
)
[[ $(wc -l <<< "$filtered") == 3 ]] || fail "unexpected fstab after the filter: $filtered"
[[ $filtered != *swap* && $filtered == *aaaa*bbbb*dddd* ]] || fail "unexpected fstab after the filter: $filtered"
swap_line=$(line_of "$pre" "printf 'UUID=%s\\tnone\\tswap\\tdefaults\\t0 0\\n' \"\$swap_uuid\" >> /mnt/etc/fstab")
(( swap_line == $(first_match "$pre" '^genfstab -U /mnt ') + 1 )) || fail 'the swap of the installation is not added after the filter'
# The ESP permissions keep the boot files private in the mount and fstab.
at=$(line_of "$pre" 'run mount -t vfat -o fmask=0137,dmask=0027 --mkdir "${TARGET_DISK}p2" /mnt/boot')
top_level "$pre" "$at" 'the ESP mount'
(( at < swap_line )) || fail 'the ESP is mounted after genfstab'
at=$(line_of "$pre" "run sed -i '/\\/boot/ s/fmask=[0-9]\\{4\\}/fmask=0137/; s/dmask=[0-9]\\{4\\}/dmask=0027/' /mnt/etc/fstab")
top_level "$pre" "$at" 'the ESP fstab permissions'
(( swap_line < at )) || fail 'the ESP permissions are set before genfstab'

# Wheel needs a password, and its drop-in is checked before installation.
if grep -n 'NOPASSWD' "$post"; then
  fail 'the installer sudoers content allows passwordless sudo'
fi
previous=0
for text in \
  'echo '\''%wheel ALL=(ALL:ALL) ALL'\'' > "$sudoers_tmp"' \
  'run visudo -cf "$sudoers_tmp"' \
  'run install -m 0440 "$sudoers_tmp" /etc/sudoers.d/10-wheel'; do
  at=$(line_of "$post" "$text")
  top_level "$post" "$at" "'$text'"
  (( previous < at )) || fail "the sudoers setup is out of order: $text"
  previous=$at
done
at=$(line_of "$post" 'user_groups="wheel,audio,video,games,power"')
top_level "$post" "$at" 'the initial user groups'

# The kernel command line unlocks the system volume and names root and the
# resume device.
assignment=$(grep -E '^CMDLINE="' "$post")
[[ $(wc -l <<< "$assignment") == 1 ]] || fail 'expected one CMDLINE assignment'
LUKS_UUID=1111 SWAP_UUID=2222 VG_NAME=vg
eval "$assignment"
[[ " $CMDLINE " == *' rd.luks.name=1111=cryptlvm '* ]] || fail "the command line does not unlock the system volume: $CMDLINE"
[[ " $CMDLINE " == *' root=/dev/vg/root '* ]] || fail "the command line has no root: $CMDLINE"
[[ " $CMDLINE " == *' resume=UUID=2222 '* ]] || fail "the command line has no resume device: $CMDLINE"
# That command line goes into the unified kernel images.
uki=$(line_of "$post" 'configure_uki / /boot "$CMDLINE"')
top_level "$post" "$uki" 'the configuration of the unified kernel images'
(( $(first_match "$post" '^CMDLINE="') < uki )) || fail 'the unified kernel images are configured before the command line is set'

# Register and verify the loader before Secure Boot, remove old entries last.
register=$(line_of "$post" 'register_firmware_loader "$esp_uuid" /sys/firmware/efi/efivars "$SCRIPT_DIR/loader-ids"')
secure=$(line_of "$post" '  configure_secure_boot /boot')
remove=$(line_of "$post" 'remove_other_firmware_entries "$esp_uuid" /sys/firmware/efi/efivars "$SCRIPT_DIR/loader-ids"')
(( register < secure && secure < remove )) || fail 'firmware registration, Secure Boot and removal are out of order'
(( $(first_match "$post" 'die "Missing or empty boot file: \$file"') < register )) ||
  fail 'the loader is registered before the boot files are checked'
files=$(line_of "$post" 'for file in /boot/EFI/systemd/systemd-bootx64.efi /boot/EFI/BOOT/BOOTX64.EFI /boot/loader/loader.conf "${ukis[@]}"; do')
(( $(first_match "$post" 'die "Missing or empty boot file: \$file"') == files + 1 )) ||
  fail 'the check of the boot files does not follow their list'
top_level "$post" "$files" 'the check of the boot files'
top_level "$post" "$register" 'the firmware loader registration'
top_level "$post" "$remove" 'the removal of old firmware entries'
(( $(line_of "$post" 'echo boot-entry > "$SCRIPT_DIR/stage"') == register - 1 )) ||
  fail 'the boot-entry stage is not written directly before registration'
(( $(line_of "$post" '  echo secure-boot > "$SCRIPT_DIR/stage"') == secure - 1 )) ||
  fail 'the secure-boot stage is not written directly before Secure Boot setup'
(( $(line_of "$post" 'echo old-entries > "$SCRIPT_DIR/stage"') == remove - 1 )) ||
  fail 'the old-entries stage is not written directly before removal'
completed=$(line_of "$pre" '  chroot_complete=1')
(( completed == $(line_of "$pre" 'if arch-chroot -S /mnt /root/install/01-post-chroot.sh; then') + 1 )) ||
  fail 'chroot success is not recorded immediately'
inside_block "$pre" "$completed" 'the chroot completion flag' 'if arch-chroot -S /mnt /root/install/01-post-chroot.sh; then'

# Manual mode explains the live dbx update only for Secure Boot hosts.
manual=$(line_of "$pre" '    n|no)')
chroot_hint=$(line_of "$pre" '      verbose "  arch-chroot -S /mnt /root/install/01-post-chroot.sh"')
final_hint=$(line_of "$pre" '      verbose "After the chroot succeeds, run: rm -rf /mnt/root/install && umount -R /mnt && poweroff"')
(( manual < chroot_hint && final_hint < $(line_of "$pre" '      exit 0 ;;') )) ||
  fail 'manual instructions are outside the n|no branch'
previous=$chroot_hint
for text in \
  '        verbose "After the chroot succeeds, fill the revocation list (dbx) from this live system:"' \
  '        verbose "  fwupdtool get-devices --plugins uefi-dbx shows the Device ID; then run fwupdtool update DEVICE-ID."' \
  '        verbose "  fwupdtool get-updates DEVICE-ID must then report no update."'; do
  at=$(line_of "$pre" "$text")
  (( previous < at && at < final_hint )) || fail 'manual dbx instructions are out of order'
  inside_block "$pre" "$at" 'the manual dbx instructions' \
    $'while true; do\ncase "${chroot_confirm,,}" in\nif [[ "$SECURE_BOOT" == 1 ]]; then'
  previous=$at
done

# What a host gets depends on the switches of its host env and on its package
# lists, not on its name: a new or renamed host must not lose Secure Boot,
# the boot splash or the cache setup unnoticed. Only the parts for the
# hardware of the desktop still ask for pc.
if grep -n -E 'HOST"? == nb' "$pre" "$post" "$common/lib.sh"; then
  fail 'a script compares the host name with nb'
fi
# setup-home-cache.sh takes the value of HOME_CACHE, not a host name.
if grep -n -E '== (pc|nb)\b' "$common/setup-home-cache.sh"; then
  fail 'setup-home-cache.sh asks for a host name'
fi
grep -q -x -F '[[ $# == 1 && ( $1 == lan || $1 == transfer ) ]] || die "Usage: ${0##*/} lan|transfer"' \
  "$common/setup-home-cache.sh" || fail 'setup-home-cache.sh does not take lan or transfer'

# guarded FILE CONDITION LINE...: each LINE stands directly inside the block
# that CONDITION opens, and that block stands outside every other.
guarded() {
  local file=$1 condition=$2 text at
  shift 2
  for text in "$@"; do
    at=$(line_of "$file" "$text")
    inside_block "$file" "$at" "'$text'" "$condition"
  done
}
guarded "$pre" 'if [[ "$SECURE_BOOT" == 1 ]]; then' \
  '  require_secure_boot_setup /sys/firmware/efi/efivars' \
  '  run install -m 600 "$SCRIPT_DIR/secure-boot.sh" "$STAGE_DIR/secure-boot.sh"'
guarded "$post" 'if [[ "$SECURE_BOOT" == 1 ]]; then' '  configure_secure_boot /boot'
if grep -n dbx "$post"; then
  fail '01-post-chroot.sh still mentions dbx'
fi
guarded "$pre" 'if [[ "$SECURE_BOOT" == 1 ]]; then' \
  '  source "$SCRIPT_DIR/secure-boot.sh"' \
  '  prepare_dbx_update' \
  '  dbx_pending=1' \
  '  update_dbx /sys/firmware/efi/efivars' \
  '  dbx_pending=0'
prepare=$(line_of "$pre" '  prepare_dbx_update')
keyring=$(line_of "$pre" 'run pacman -Syy --needed --noconfirm archlinux-keyring')
preflight=$(line_of "$pre" 'run bash "$SCRIPT_DIR/preflight.sh" "$HOST"')
(( $(line_of "$pre" '  source "$SCRIPT_DIR/secure-boot.sh"') < prepare &&
   keyring < prepare && prepare < preflight && prepare < first_change )) ||
  fail 'dbx preparation must follow the keyring and precede preflight and disk changes'
update=$(line_of "$pre" '  update_dbx /sys/firmware/efi/efivars')
(( completed < update && update < $(line_of "$pre" 'verbose "Installation complete."') )) ||
  fail 'dbx update must follow the chroot block and precede Installation complete'
(( $(line_of "$pre" '  dbx_pending=1') == update - 1 &&
   $(line_of "$pre" '  dbx_pending=0') == update + 1 )) ||
  fail 'dbx_pending must surround the dbx update'
guarded "$post" 'if [[ "$PLYMOUTH" == 1 ]]; then' '  CMDLINE+=" splash"' '  cat > /etc/plymouth/plymouthd.conf <<'\''EOF'\'''
guarded "$pre" 'if [[ "$HOME_CACHE" != static ]]; then' \
  '  add_cache_server_if_reachable /etc/pacman.conf install' \
  '  run install -m 755 "$SCRIPT_DIR/setup-home-cache.sh" "$SCRIPT_DIR/pacman-home-cache" \' \
  '    "$SCRIPT_DIR/verify-nas-host-key" "$STAGE_DIR/"'
guarded "$pre" 'if [[ "$HOME_CACHE" == transfer ]]; then' \
  '  run install -m 755 "$SCRIPT_DIR/pacman-home-cache-monitor" "$STAGE_DIR/"'
guarded "$post" 'if [[ "$HOME_CACHE" != static ]]; then' \
  '  add_cache_server_if_reachable /etc/pacman.conf install' \
  '  run env SYSTEMD_OFFLINE=1 bash "$SCRIPT_DIR/setup-home-cache.sh" "$HOME_CACHE"'
# yay runs only for a host with AUR packages.
guarded "$post" 'if (( ${#AUR_PKGS[@]} )); then' \
  "  echo 'Defaults!/usr/bin/pacman passwd_timeout=0' >> \"\$sudoers_tmp\"" \
  '  verbose "Installing AUR packages for $HOST."'
guarded "$post" 'if [[ " ${HOST_CHROOT_PKGS[*]} " == *" pkgfile "* ]]; then' '  run systemctl enable pkgfile-update.timer'
guarded "$post" 'if [[ " ${HOST_CHROOT_PKGS[*]} " == *" pkgfile "* ]]; then' '  run pkgfile --update'
at=$(line_of "$post" 'run systemctl enable reflector.timer')
top_level "$post" "$at" 'the reflector timer enablement'
if grep -n -E 'systemctl enable .*reflector\.service' "$post"; then
  fail 'reflector.service is enabled at boot'
fi
if grep -n 'reflector.service' "$common/../README.md"; then
  fail 'README still describes reflector.service at boot'
fi
# The user joins the groups of the host env.
guarded "$post" 'for group in "${EXTRA_GROUPS[@]}"; do' '  user_groups+=",$group"'

# Repository system files are staged for the selected user and host, then
# installed after the packages. NetworkManager requires private profiles.
guarded "$pre" $'for source_dir in "$REPO_DIR/system/users/$USERNAME" "$REPO_DIR/system/hosts/$HOST"; do\nif [[ -d "$source_dir" ]]; then' \
  '    run cp -R "$source_dir/." "$STAGE_DIR/etc/"'
guarded "$post" $'if [[ -d "$SCRIPT_DIR/etc" ]]; then\nfind . -type f -print0 | while IFS= read -r -d \'\' file; do' \
  '      install -Dm "$mode" -- "$file" "/etc/${file#./}"'
guarded "$post" $'if [[ -d "$SCRIPT_DIR/etc" ]]; then\nfind . -type f -print0 | while IFS= read -r -d \'\' file; do\nif [[ "$file" == ./NetworkManager/system-connections/*.nmconnection ]]; then' \
  '        mode=0600'

# Move the kernels to the preset paths before rebuilding and checking UKIs.
copied=$(line_of "$post" '    run install -D -m 644 "/boot/vmlinuz-$kernel" "/usr/lib/kernel-copy/vmlinuz-$kernel"')
(( uki < copied && uki < $(first_match "$post" '^run pacman -Syyu ') )) ||
  fail 'the private kernel directory is configured after the kernel copy or package hooks'
guarded "$post" $'for kernel in "${UKI_KERNELS[@]}"; do\nif [[ -e "/boot/vmlinuz-$kernel" ]]; then' \
  '    run install -D -m 644 "/boot/vmlinuz-$kernel" "/usr/lib/kernel-copy/vmlinuz-$kernel"' \
  '    run rm -f -- "/boot/vmlinuz-$kernel"'
generated=$(line_of "$post" 'run mkinitcpio -P')
top_level "$post" "$generated" 'the generation of unified kernel images'
guarded "$post" 'for uki in "${ukis[@]}"; do' \
  '  [[ -s "$uki" ]] || die "Missing unified kernel image $uki after mkinitcpio."'
guarded "$post" 'for kernel in "${UKI_KERNELS[@]}"; do' \
  '  run rm -f -- "/boot/initramfs-$kernel.img" "/boot/initramfs-$kernel-fallback.img"'
guarded "$post" 'if command -v dkms > /dev/null; then' \
  '  check_dkms_modules || die "DKMS did not install every module. Check it with: dkms status"'

# firewalld belongs to the enabled services on every host.
services=$(line_of "$post" 'run systemctl enable sshd.service NetworkManager.service fstrim.timer \')
top_level "$post" "$services" 'the enabled services'
(( $(line_of "$post" '  paccache.timer avahi-daemon.service cups.service bluetooth.service \') == services + 1 &&
   $(line_of "$post" '  firewalld.service plasmalogin.service') == services + 2 )) ||
  fail 'firewalld is not in the enabled services'
guarded "$post" $'if [[ "$HOST" == pc ]]; then\nif [[ "$(firewall-offline-cmd --get-default-zone)" != public ]]; then' \
  '    run firewall-offline-cmd --set-default-zone=public'
guarded "$post" 'if [[ "$HOST" == pc ]]; then' \
  '  run firewall-offline-cmd --zone=libvirt --add-interface=virbr0' \
  '  run firewall-offline-cmd --check-config'

# The staged shell setup and the selected AUR packages run as the new user.
shell_setup=$(line_of "$post" '    env HOME="/home/$USERNAME" USER="$USERNAME" LOGNAME="$USERNAME" bash -s < "$SCRIPT_DIR/setup-zsh.sh"')
inside_block "$post" "$shell_setup" 'the shell setup' 'if [[ -f "$SCRIPT_DIR/setup-zsh.sh" ]]; then'
[[ $(sed -n "$((shell_setup - 1))p" "$post") == '  run setpriv --reuid "$USERNAME" --regid users --init-groups \' ]] ||
  fail 'the shell setup does not run as the new user'
aur=$(line_of "$post" '    yay -S --needed "${AUR_PKGS[@]}"')
inside_block "$post" "$aur" 'the AUR installation' 'if (( ${#AUR_PKGS[@]} )); then'
[[ $(sed -n "$((aur - 2)),$((aur - 1))p" "$post") == '  run setpriv --reuid "$USERNAME" --regid users --init-groups \
    env HOME="/home/$USERNAME" XDG_CONFIG_HOME="/home/$USERNAME/.config" USER="$USERNAME" LOGNAME="$USERNAME" \' ]] ||
  fail 'the AUR installation does not run as the new user'
(( $(line_of "$post" '  CMDLINE+=" splash"') < uki )) || fail 'the splash is added after the UKI command line is written'
# The UUIDs of the command line are read from the devices before it is built.
for text in 'LUKS_UUID=$(device_tag UUID "${TARGET_DISK}p3")' 'SWAP_UUID=$(device_tag UUID "/dev/$VG_NAME/swap")'; do
  at=$(line_of "$post" "$text")
  top_level "$post" "$at" "'$text'"
  (( at < uki )) || fail "the command line is written before: $text"
done
grep -q '^CMDLINE="rd\.luks\.name=\$LUKS_UUID=cryptlvm root=/dev/\$VG_NAME/root resume=UUID=\$SWAP_UUID ' "$post" ||
  fail 'the command line does not name the LUKS volume and the resume device'
guarded "$post" $'if [[ "$PLYMOUTH" == 1 ]]; then\nfor uki in "${ukis[@]}"; do\nif ! lsinitcpio "$uki" | grep -E \'^(\\./|/)?usr/share/plymouth/themes/arch-os/arch-os\\.plymouth$\' > /dev/null; then' \
  '      die "The unified kernel image $uki does not contain the Arch OS Plymouth theme."'

# The cache setup connects pacman and all NetworkManager dispatcher phases
# to the installed helper.
cache="$common/setup-home-cache.sh"
at=$(line_of "$cache" 'add_cache_server /etc/pacman.conf home-network')
top_level "$cache" "$at" 'the home cache include'
at=$(line_of "$cache" 'install -Dm755 "$script_dir/pacman-home-cache" "$helper"')
top_level "$cache" "$at" 'the cache helper installation'
guarded "$cache" 'for dir in "$dispatcher" "$dispatcher/pre-up.d" "$dispatcher/pre-down.d"; do' \
  '  ensure_link "$helper" "$dir/90-pacman-home-cache"'

# A completed installation stops if unmounting fails before power-off.
at=$(line_of "$pre" '  unmount_target /mnt || die "Could not unmount /mnt. The installation is complete; see the list above."')
(( at > $(line_of "$pre" 'verbose "Installation complete."') )) ||
  fail 'the final unmount is before installation completion'
[[ $(sed -n "$((at - 1)),$((at + 1))p" "$pre") == '  cd /
  unmount_target /mnt || die "Could not unmount /mnt. The installation is complete; see the list above."
  run poweroff' ]] || fail 'the final unmount must follow cd / and precede poweroff'
