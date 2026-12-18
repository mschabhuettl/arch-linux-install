#!/bin/bash
#
# 01-post-chroot.sh - runs INSIDE the arch-chroot of the freshly installed
# system. Normally invoked automatically by 00-pre-chroot.sh via:
#   arch-chroot -S /mnt /root/install/01-post-chroot.sh
#
# Expects lib.sh, defaults.env, host.env and state.env next to itself
# (staged there by 00-pre-chroot.sh).

# Variables referenced below are assigned in the sourced env files.
# shellcheck disable=SC2154
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=defaults.env
source "$SCRIPT_DIR/defaults.env"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/host.env"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/state.env"

require_root
require_vars USERNAME VG_NAME TIMEZONE KEYMAP LOCALE_LANG GEN_LOCALES \
  CACHE_SERVER REFLECTOR_COUNTRIES COMMON_PKGS HOSTNAME SWAP_SIZE ROOT_SIZE \
  GPU TIMESYNC POWER MODULES_EXTRA EXTRA_PKGS CMDLINE_EXTRA TARGET_DISK HOST \
  UCODE

verbose "Running post-chroot setup for host '$HOST' ($HOSTNAME) on $TARGET_DISK."

# Steps that may fail without stopping the installation report here. The end
# of the script lists them again and saves them in /root/install-problems.txt.
problems=()
problem() {
  error_message "$1"
  problems+=("$1")
}

# --- host switches -> concrete settings --------------------------------------
case "$UCODE" in
  amd|intel) ;;
  *) die "Unknown UCODE '$UCODE' (expected amd or intel)." ;;
esac

case "$GPU" in
  nvidia)
    GPU_PKGS=(nvidia-open-dkms)
    GPU_MODULES=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)
    GPU_CMDLINE="nvidia_drm.modeset=1 nvidia_drm.fbdev=1"
    # The kms hook must be omitted with the NVIDIA driver.
    USE_KMS_HOOK=0
    ;;
  amdgpu)
    GPU_PKGS=(mesa)
    GPU_MODULES=(amdgpu)
    GPU_CMDLINE=""
    USE_KMS_HOOK=1
    ;;
  intel)
    GPU_PKGS=(mesa)
    GPU_MODULES=(i915)
    GPU_CMDLINE=""
    USE_KMS_HOOK=1
    ;;
  *)
    die "Unknown GPU '$GPU' (expected nvidia, amdgpu or intel)."
    ;;
esac

case "$POWER" in
  ppd) POWER_PKGS=(power-profiles-daemon) ;;
  tuned) POWER_PKGS=(tuned) ;;
  tlp) POWER_PKGS=(tlp) ;;
  *)   die "Unknown POWER '$POWER' (expected ppd, tuned or tlp)." ;;
esac

case "$TIMESYNC" in
  timesyncd) TIMESYNC_PKGS=() ;;
  chrony)    TIMESYNC_PKGS=(chrony) ;;
  *)         die "Unknown TIMESYNC '$TIMESYNC' (expected timesyncd or chrony)." ;;
esac

# --- timezone / clock / locale / hostname ------------------------------------
verbose "Setting timezone and hardware clock."
run ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
run hwclock --utc --systohc

verbose "Generating locales."
for locale in "${GEN_LOCALES[@]}"; do
  run sed -i "/^#${locale} UTF-8/s/^#//" /etc/locale.gen
done
run locale-gen

echo "LANG=$LOCALE_LANG" > /etc/locale.conf
echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf
echo "$HOSTNAME" > /etc/hostname
verbose "Locale, keymap and hostname ($HOSTNAME) set."

verbose "Configuring /etc/hosts."
printf '127.0.1.1\t%s\n' "$HOSTNAME" >> /etc/hosts

# --- root password -----------------------------------------------------------
verbose "Setting root password."
run passwd

# --- pacman / mirrors on the target system -----------------------------------
verbose "Updating mirrorlist with reflector."
run reflector --save /etc/pacman.d/mirrorlist --protocol https \
  --country "$REFLECTOR_COUNTRIES" --latest 5 --sort age

# --- bootloader --------------------------------------------------------------
verbose "Preparing systemd-boot files on the EFI System Partition."
esp="${TARGET_DISK}p2"
[[ "$(findmnt -nro MAJ:MIN --mountpoint /boot)" == "$(lsblk -dnro MAJ:MIN "$esp")" ]] ||
  die "The selected system disk's ESP is not mounted at /boot."
run bootctl --esp-path=/boot --variables=no install

LUKS_UUID=$(blkid -s UUID -o value "${TARGET_DISK}p3")
SWAP_UUID=$(blkid -s UUID -o value "/dev/$VG_NAME/swap")
verbose "LUKS partition UUID: $LUKS_UUID"
verbose "Swap LV UUID: $SWAP_UUID"

CMDLINE="rd.luks.name=$LUKS_UUID=cryptlvm root=/dev/$VG_NAME/root resume=UUID=$SWAP_UUID rd.luks.options=timeout=0 rootflags=x-systemd.device-timeout=0 vt.global_cursor_default=0"
if [[ -n "$GPU_CMDLINE" ]]; then
  CMDLINE+=" $GPU_CMDLINE"
fi
CMDLINE+=" ipv6.disable=1"
plymouth_hook=()
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  plymouth_hook=(plymouth)
  CMDLINE+=" splash"
fi
CMDLINE+=" quiet"
if [[ -n "$CMDLINE_EXTRA" ]]; then
  CMDLINE+=" $CMDLINE_EXTRA"
fi

# Write the UKI presets before the package transaction, whose hooks already
# run mkinitcpio. Without /etc/kernel/cmdline it would embed the ISO's.
configure_uki / /boot "$CMDLINE"
ukis=()
for kernel in "${UKI_KERNELS[@]}"; do
  ukis+=("/boot/$(uki_path "$kernel")")
done

verbose "Boot loader configuration and unified kernel image presets prepared."

# --- package installation (single interactive transaction) -------------------
verbose "Upgrading the system and installing packages (interactive, answer pacman's prompts)."
pkgs=("${COMMON_PKGS[@]}" "${GPU_PKGS[@]}" "${POWER_PKGS[@]}" "${TIMESYNC_PKGS[@]}" "${EXTRA_PKGS[@]}")
if [[ "$GAMING" == 1 ]]; then
  if ! pacman-conf --repo-list | grep -Fx multilib > /dev/null; then
    cat >> /etc/pacman.conf <<'EOF'

[multilib]
Include = /etc/pacman.d/mirrorlist
EOF
  fi
  pkgs+=("${GAMING_PKGS[@]}")
fi
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  # All package downloads in the chroot still use the live ISO's network.
  add_cache_server /etc/pacman.conf install
else
  add_cache_server /etc/pacman.conf
fi
run pacman -Syyu --needed "${pkgs[@]}"

# Install selected /etc files without changing existing directories.
if [[ -d "$SCRIPT_DIR/etc" ]]; then
  (
    cd "$SCRIPT_DIR/etc"
    find . -type f -print0 | while IFS= read -r -d '' file; do
      mode=0644
      if [[ "$file" == ./NetworkManager/system-connections/*.nmconnection ]]; then
        mode=0600
      fi
      install -Dm "$mode" -- "$file" "/etc/${file#./}"
    done
  )
fi

# --- initramfs --------------------------------------------------------------
verbose "Configuring mkinitcpio."
hooks=(base systemd "${plymouth_hook[@]}" autodetect microcode modconf)
if [[ "$USE_KMS_HOOK" -eq 1 ]]; then
  hooks+=(kms)
fi
hooks+=(keyboard sd-vconsole block sd-encrypt lvm2 filesystems fsck)

modules=("${MODULES_EXTRA[@]}" "${GPU_MODULES[@]}" vfat fat)
run install -d -m 755 /etc/mkinitcpio.conf.d
cat > /etc/mkinitcpio.conf.d/90-install.conf <<EOF
HOOKS=(${hooks[*]})
MODULES=(${modules[*]})
EOF

verbose "Generating the bootable unified kernel images before user and AUR setup."
run mkinitcpio -P
for uki in "${ukis[@]}"; do
  [[ -s "$uki" ]] || die "Missing unified kernel image $uki after mkinitcpio."
done
# pacstrap built a separate initramfs before the UKI presets existed.
for kernel in "${UKI_KERNELS[@]}"; do
  run rm -f -- "/boot/initramfs-$kernel.img" "/boot/initramfs-$kernel-fallback.img"
done
# pacman only prints errors of its hooks. Missing NVIDIA modules already stop
# mkinitcpio above, but others such as VirtualBox's would go unnoticed. Check
# each DKMS module for each kernel with headers.
if command -v dkms > /dev/null; then
  mapfile -t dkms_modules < <(dkms status | awk -F'[,:]' 'NF { print $1 }' | sort -u)
  for build in /usr/lib/modules/*/build; do
    [[ -e "$build" ]] || continue
    kver=${build%/build}
    kver=${kver##*/}
    for module in "${dkms_modules[@]}"; do
      dkms_state=$(dkms status "$module" -k "$kver" 2>&1) || true
      if [[ "$dkms_state" != *': installed'* ]]; then
        problem "DKMS did not install $module for kernel $kver. Check it with: dkms status"
      fi
    done
  done
fi

# --- services ----------------------------------------------------------------
verbose "Configuring services."
run systemctl enable sshd.service NetworkManager.service fstrim.timer \
  paccache.timer avahi-daemon.service cups.service bluetooth.service \
  firewalld.service plasmalogin.service

# reflector: run once at boot and refresh daily via the timer, with the same
# countries as during installation.
reflector_conf=/etc/xdg/reflector/reflector.conf
run sed -i '/^[[:space:]]*--country[[:space:]]/d' "$reflector_conf"
printf -- '--country %s\n' "$REFLECTOR_COUNTRIES" >> "$reflector_conf"
run install -d -m 755 /etc/systemd/system/reflector.timer.d
cat > /etc/systemd/system/reflector.timer.d/override.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=daily
EOF
run systemctl enable reflector.service reflector.timer

if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  # The command-not-found plugin of Oh My Zsh looks up missing commands with
  # pkgfile. Fill its database now, the timer refreshes it daily.
  run systemctl enable pkgfile-update.timer
  try pkgfile --update ||
    problem "The pkgfile database is missing. Run sudo pkgfile --update or wait for pkgfile-update.timer."
fi

# mDNS via avahi/nss-mdns instead of systemd-resolved.
run sed -i '/^hosts:/ s/resolve/mdns_minimal [NOTFOUND=return] resolve/' /etc/nsswitch.conf
run systemctl disable systemd-resolved.service

case "$TIMESYNC" in
  timesyncd)
    run systemctl enable systemd-timesyncd.service
    ;;
  chrony)
    run systemctl disable systemd-timesyncd.service
    run systemctl enable chronyd.service
    ;;
esac

case "$POWER" in
  tuned)
    run systemctl mask power-profiles-daemon.service
    run systemctl enable tuned.service
    ;;
  ppd)
    run systemctl enable power-profiles-daemon.service
    ;;
  tlp)
    run systemctl enable tlp.service
    # Per TLP docs: mask rfkill units to avoid conflicts with radio switching.
    run systemctl mask systemd-rfkill.service systemd-rfkill.socket
    ;;
esac

verbose "Services configured."

if [[ "$HOST" == pc ]]; then
  if [[ "$(firewall-offline-cmd --get-default-zone)" != public ]]; then
    run firewall-offline-cmd --set-default-zone=public
  fi
  run firewall-offline-cmd --zone=libvirt --add-interface=virbr0
  run firewall-offline-cmd --check-config
  run systemctl enable libvirtd.service
  run install -d -m 0755 /etc/libvirt/qemu/networks/autostart
  for network in default nwbridge; do
    run ln -sfn "../$network.xml" "/etc/libvirt/qemu/networks/autostart/$network.xml"
  done
fi

# --- sudo --------------------------------------------------------------------
verbose "Configuring sudo (wheel group) via /etc/sudoers.d/ drop-in."
sudoers_tmp=$(mktemp)
echo '%wheel ALL=(ALL:ALL) ALL' > "$sudoers_tmp"
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  echo 'Defaults!/usr/bin/pacman passwd_timeout=0' >> "$sudoers_tmp"
fi
run visudo -cf "$sudoers_tmp"
run install -m 0440 "$sudoers_tmp" /etc/sudoers.d/10-wheel
rm -f "$sudoers_tmp"

# --- user --------------------------------------------------------------------
verbose "Creating user '$USERNAME'."
user_groups="wheel,audio,video,games,power"
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  user_groups+=",uucp"
fi
if [[ "$GAMING" == 1 ]]; then
  user_groups+=",gamemode"
fi
if [[ "$HOST" == pc ]]; then
  user_groups+=",libvirt,kvm,vboxusers"
fi
useradd_args=(-m -g users -G "$user_groups" -s /bin/zsh)
if [[ -n "${USER_UID:-}" ]]; then
  useradd_args+=(-u "$USER_UID")
fi
run useradd "${useradd_args[@]}" "$USERNAME"
verbose "Setting password for '$USERNAME'."
run passwd "$USERNAME"

# Create the XDG user directories (~/Downloads etc.) deterministically now.
# setpriv avoids PAM (unlike runuser/su), which keeps this chroot-safe.
verbose "Creating XDG user directories for '$USERNAME'."
run setpriv --reuid "$USERNAME" --regid users --init-groups \
  env HOME="/home/$USERNAME" LC_ALL="$LOCALE_LANG" xdg-user-dirs-update

# --- environment -------------------------------------------------------------
verbose "Setting XDG base directory variables in /etc/security/pam_env.conf."
cat >> /etc/security/pam_env.conf <<'EOF'
XDG_CONFIG_HOME  DEFAULT=@{HOME}/.config
XDG_CACHE_HOME   DEFAULT=@{HOME}/.cache
XDG_DATA_HOME    DEFAULT=@{HOME}/.local/share
XDG_STATE_HOME   DEFAULT=@{HOME}/.local/state
EOF

# Firefox 121+ and Thunderbird 128+ use Wayland by default in a Wayland
# session, so they need no MOZ_ENABLE_WAYLAND.
if [[ "$GPU" == nvidia ]]; then
  verbose "Selecting the NVIDIA GLX library for desktop logins."
  touch /etc/environment
  env_tmp=$(mktemp /etc/.environment.XXXXXX)
  awk '
    /^[[:blank:]]*(export[[:blank:]]+)?__GLX_VENDOR_LIBRARY_NAME[[:blank:]]*=/ { next }
    { print }
    END { print "__GLX_VENDOR_LIBRARY_NAME=nvidia" }
  ' /etc/environment > "$env_tmp"
  chmod --reference=/etc/environment "$env_tmp"
  mv -f "$env_tmp" /etc/environment
fi

# --- user configuration ------------------------------------------------------
# Root reads the staged archives. Only the new user writes into their home.
for layer in common user; do
  archive="$SCRIPT_DIR/home-$layer.tar"
  if [[ -f "$archive" ]]; then
    verbose "Applying $layer home configuration for '$USERNAME'."
    run setpriv --reuid "$USERNAME" --regid users --init-groups \
      tar --extract --file=- --directory="/home/$USERNAME" \
      --no-same-owner --same-permissions --no-overwrite-dir < "$archive"
  fi
done

if [[ "$HOST" == pc ]]; then
  user_home="/home/$USERNAME"
  vm_dir="$user_home/VMs"
  run install -d -o "$USERNAME" -g users -m 0700 "$vm_dir" "$vm_dir/disks" "$vm_dir/isos"
  run setfacl -m u:libvirt-qemu:--x,g::---,m::--x,o::--- "$user_home"
  run setfacl -m u:libvirt-qemu:rwx,g::---,m::rwx,o::---,d:u::rwx,d:u:libvirt-qemu:rwx,d:g::---,d:m::rwx,d:o::--- \
    "$vm_dir" "$vm_dir/disks" "$vm_dir/isos"

  run install -d -o "$USERNAME" -g users -m 0700 "$user_home/.config/libvirt"
  run install -o "$USERNAME" -g users -m 0600 /dev/stdin "$user_home/.config/libvirt/libvirt.conf" \
    <<< 'uri_default = "qemu:///system"'
  run mkdir -p /var/lib/libvirt/images /etc/libvirt/storage/autostart
  for pool in default ISOs VMs; do
    run ln -sfn "../$pool.xml" "/etc/libvirt/storage/autostart/$pool.xml"
  done
fi

if [[ "$USERNAME" == mss ]]; then
  git_user=(setpriv --reuid "$USERNAME" --regid users --init-groups
    env HOME="/home/$USERNAME" XDG_CONFIG_HOME="/home/$USERNAME/.config" git config --global)
  read -r -p "Git commit author name for $USERNAME (Enter to configure later): " author_name
  if [[ -n "$author_name" ]]; then
    read -r -p "Git commit email (Enter to skip both): " author_email
    if [[ -n "$author_email" ]]; then
      "${git_user[@]}" user.name "$author_name"
      "${git_user[@]}" user.email "$author_email"
    fi
  fi
fi

# The zsh setup downloads from GitHub. A failure must not stop the boot setup.
if [[ -f "$SCRIPT_DIR/setup-zsh.sh" ]]; then
  try setpriv --reuid "$USERNAME" --regid users --init-groups \
    env HOME="/home/$USERNAME" USER="$USERNAME" LOGNAME="$USERNAME" bash -s < "$SCRIPT_DIR/setup-zsh.sh" ||
    problem "The Oh My Zsh setup did not finish. Repeat it as $USERNAME from a checkout: bash common/setup-zsh.sh"
fi

# Bootstrap the AUR helper as the desktop user after sudo and passwd are set.
# AUR builds can fail for reasons outside this installer. A failure only skips
# those packages, so the boot entries and Secure Boot below are still set up.
aur_missing=()
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  aur_pkgs=(
    brother-mfc-j5910dw plymouth-theme-arch-os ttf-meslo-nerd-font-powerlevel10k
    zsh-theme-powerlevel10k-git arduino-ide-bin cc65-git code-features code-marketplace
    orca-slicer-bin ventoy-bin
  )
  if [[ "$HOST" == pc ]]; then
    aur_pkgs+=(virtio-win)
  fi
  if ! pacman -Q yay >/dev/null 2>&1; then
    verbose "Building yay. If sudo asks, enter the new password for '$USERNAME'."
    try setpriv --reuid "$USERNAME" --regid users --init-groups \
      env HOME="/home/$USERNAME" USER="$USERNAME" LOGNAME="$USERNAME" bash -euc '
        build_dir=$(mktemp -d)
        cleanup() { rm -rf -- "$build_dir"; }
        trap cleanup EXIT
        cd "$build_dir"
        git clone https://aur.archlinux.org/yay.git .
        makepkg -si
      ' || true
  fi
  if pacman -Q yay >/dev/null 2>&1; then
    verbose "Installing AUR packages for $HOST."
    try setpriv --reuid "$USERNAME" --regid users --init-groups \
      env HOME="/home/$USERNAME" XDG_CONFIG_HOME="/home/$USERNAME/.config" USER="$USERNAME" LOGNAME="$USERNAME" \
      yay -S --needed "${aur_pkgs[@]}" || true
  else
    error_message "yay is not installed. Skipping the AUR packages."
  fi
  for pkg in yay "${aur_pkgs[@]}"; do
    pacman -Q "$pkg" >/dev/null 2>&1 || aur_missing+=("$pkg")
  done
  if (( ${#aur_missing[@]} )); then
    problem "Missing AUR packages: ${aur_missing[*]}"
    if [[ ${aur_missing[0]} == yay ]]; then
      problem "After the first boot, build yay: git clone https://aur.archlinux.org/yay.git && cd yay && makepkg -si"
      aur_missing=("${aur_missing[@]:1}")
    fi
    if (( ${#aur_missing[@]} )); then
      problem "Install them as $USERNAME after the first boot: yay -S --needed ${aur_missing[*]}"
    fi
    if [[ " ${aur_missing[*]} " == *" plymouth-theme-arch-os "* ]]; then
      problem "Then select the theme again: sudo plymouth-set-default-theme -R arch-os"
    fi
  fi

  # The arch-os theme comes from the AUR. Arch's default theme bgrt replaces it.
  theme=arch-os
  if [[ ! -s /usr/share/plymouth/themes/$theme/$theme.plymouth ]]; then
    problem "The arch-os Plymouth theme is missing. The boot splash uses Arch's bgrt theme."
    theme=bgrt
  fi
  [[ -s /usr/share/plymouth/themes/$theme/$theme.plymouth ]] || die "Missing Plymouth theme $theme."
  verbose "Configuring the $theme boot splash."
  cat > /etc/plymouth/plymouthd.conf <<EOF
[Daemon]
Theme=$theme
DeviceScale=1
EOF
  run mkinitcpio -P
  for uki in "${ukis[@]}"; do
    if ! lsinitcpio "$uki" | grep -E "^(\./|/)?usr/share/plymouth/themes/$theme/$theme\.plymouth$" > /dev/null; then
      die "The unified kernel image $uki does not contain the $theme Plymouth theme."
    fi
  done

  # Package installation is complete. Set up cache selection for the first boot.
  run env SYSTEMD_OFFLINE=1 bash "$SCRIPT_DIR/setup-home-cache.sh" "$HOST"
fi

# Change the machine-wide firmware menu last, with the final boot files ready.
esp_device=$(lsblk -dnro MAJ:MIN "$esp")
[[ -n "$esp_device" && "$(findmnt -nro MAJ:MIN --mountpoint /boot)" == "$esp_device" ]] ||
  die "The selected system disk's ESP is not mounted at /boot."
esp_uuid=$(blkid -s PARTUUID -o value "$esp")
[[ -n "$esp_uuid" ]] || die "Cannot identify the selected EFI System Partition."
for file in /boot/EFI/systemd/systemd-bootx64.efi /boot/EFI/BOOT/BOOTX64.EFI /boot/loader/loader.conf "${ukis[@]}"; do
  [[ -s "$file" ]] || die "Missing or empty boot file: $file"
done
replace_firmware_boot_entries "$esp_uuid" /sys/firmware/efi/efivars
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  # shellcheck source=secure-boot.sh
  source "$SCRIPT_DIR/secure-boot.sh"
  configure_secure_boot /boot
  verbose "After power-off, remove the USB, enable Secure Boot in UEFI and boot Arch. Check sbctl status after login."
fi

verbose "Post-chroot setup complete."
verbose "plasmalogin.service is enabled; the system boots into the greeter."
verbose "Copy the LUKS header backups in /root/luks-backups/ to encrypted storage off this machine."
verbose "A header backup unlocks the disk with the passphrase it was made with. Replace it after changing that passphrase."
problems_file=/root/install-problems.txt
if (( ${#problems[@]} )); then
  (umask 077 && printf '%s\n' "${problems[@]}" > "$problems_file")
  error_message "Problems that did not stop the installation, also saved in $problems_file:"
  for line in "${problems[@]}"; do
    error_message "  $line"
  done
else
  rm -f -- "$problems_file"
  verbose "All steps succeeded."
fi
