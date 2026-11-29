#!/bin/bash
#
# 01-post-chroot.sh - runs INSIDE the arch-chroot of the freshly installed
# system. Normally invoked automatically by 00-pre-chroot.sh via:
#   arch-chroot /mnt /root/install/01-post-chroot.sh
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
cat >> /etc/hosts <<EOF
127.0.0.1       localhost
::1             localhost
127.0.1.1       $HOSTNAME
EOF

# --- root password -----------------------------------------------------------
verbose "Setting root password."
run passwd

# --- pacman / mirrors on the target system -----------------------------------
verbose "Adding CacheServer entries to pacman.conf."
add_cache_server /etc/pacman.conf

verbose "Updating mirrorlist with reflector."
run reflector --save /etc/pacman.d/mirrorlist --protocol https \
  --country "$REFLECTOR_COUNTRIES" --latest 5 --sort age

# --- bootloader --------------------------------------------------------------
verbose "Installing systemd-boot."
run bootctl install

LUKS_UUID=$(blkid -s UUID -o value "${TARGET_DISK}p3")
SWAP_UUID=$(blkid -s UUID -o value "/dev/$VG_NAME/swap")
verbose "LUKS partition UUID: $LUKS_UUID"
verbose "Swap LV UUID: $SWAP_UUID"

CMDLINE="rd.luks.name=$LUKS_UUID=cryptlvm root=/dev/$VG_NAME/root resume=UUID=$SWAP_UUID rd.luks.options=timeout=0 rootflags=x-systemd.device-timeout=0 vt.global_cursor_default=0"
if [[ -n "$GPU_CMDLINE" ]]; then
  CMDLINE+=" $GPU_CMDLINE"
fi
CMDLINE+=" ipv6.disable=1 quiet"
if [[ -n "$CMDLINE_EXTRA" ]]; then
  CMDLINE+=" $CMDLINE_EXTRA"
fi

cat > /boot/loader/loader.conf <<EOF
default  arch.conf
timeout  4
console-mode max
editor   no
EOF

cat > /boot/loader/entries/arch.conf <<EOF
title   Arch Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options $CMDLINE
EOF

cat > /boot/loader/entries/arch-fallback.conf <<EOF
title   Arch Linux (fallback initramfs)
linux   /vmlinuz-linux
initrd  /initramfs-linux-fallback.img
options $CMDLINE
EOF
verbose "Bootloader installed and configured."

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
run pacman -Syyu --needed "${pkgs[@]}"

# Install selected /etc files without changing existing directories.
if [[ -d "$SCRIPT_DIR/etc" ]]; then
  (
    cd "$SCRIPT_DIR/etc"
    find . -type f -print0 | while IFS= read -r -d '' file; do
      install -Dm644 -- "$file" "/etc/${file#./}"
    done
  )
fi

# --- initramfs (write all configs first, rebuild once) -----------------------
verbose "Configuring mkinitcpio."
hooks=(base systemd)
if [[ -f "$SCRIPT_DIR/etc/plymouth/plymouthd.conf" ]]; then
  # Pinned theme assets; the upstream install/build scripts are unnecessary.
  theme_revision=b71cdf589b389c367a66dba129712388b528f484
  theme_dir=$(mktemp -d)
  run git -C "$theme_dir" init -q
  run git -C "$theme_dir" fetch -q --depth=1 https://github.com/murkl/plymouth-theme-arch-os.git "$theme_revision"
  run git -C "$theme_dir" checkout -q --detach "$theme_revision"
  run install -d /usr/share/plymouth/themes/arch-os
  run install -m644 "$theme_dir"/src/*.png "$theme_dir/src/arch-os.plymouth" /usr/share/plymouth/themes/arch-os/
  run install -Dm644 "$theme_dir/LICENSE" /usr/share/licenses/plymouth-theme-arch-os/LICENSE
  run rm -rf -- "$theme_dir"
  hooks+=(plymouth)
fi
hooks+=(autodetect microcode modconf)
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

if [[ "$GPU" == "nvidia" ]]; then
  echo "options nvidia NVreg_PreserveVideoMemoryAllocations=1 NVreg_TemporaryFilePath=/var/tmp" \
    > /etc/modprobe.d/nvidia-power-management.conf
  verbose "NVIDIA power management modprobe options written."
fi

verbose "Generating initramfs (single pass)."
run mkinitcpio -P

# --- services ----------------------------------------------------------------
verbose "Configuring services."
run systemctl enable sshd.service NetworkManager.service fstrim.timer \
  avahi-daemon.service cups.service bluetooth.service firewalld.service \
  plasmalogin.service

# reflector: run once at boot and refresh daily via the timer.
run sed -i 's/^#\s*--country/--country/' /etc/xdg/reflector/reflector.conf
run install -d -m 755 /etc/systemd/system/reflector.timer.d
cat > /etc/systemd/system/reflector.timer.d/override.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=daily
EOF
run systemctl enable reflector.service reflector.timer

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

if [[ "$GPU" == "nvidia" ]]; then
  run systemctl enable nvidia-suspend.service nvidia-hibernate.service nvidia-resume.service
fi
verbose "Services configured."

if [[ "$HOST" == pc ]]; then
  run systemctl enable libvirtd.service
fi

# --- sudo --------------------------------------------------------------------
verbose "Configuring sudo (wheel group) via /etc/sudoers.d/ drop-in."
sudoers_tmp=$(mktemp)
echo '%wheel ALL=(ALL:ALL) ALL' > "$sudoers_tmp"
run visudo -cf "$sudoers_tmp"
run install -m 0440 "$sudoers_tmp" /etc/sudoers.d/10-wheel
rm -f "$sudoers_tmp"

# --- user --------------------------------------------------------------------
verbose "Creating user '$USERNAME'."
user_groups="wheel,audio,video,games,power"
if [[ "$GAMING" == 1 ]]; then
  user_groups+=",gamemode"
fi
if [[ "$HOST" == pc ]]; then
  user_groups+=",libvirt,kvm"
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

# --- user configuration ------------------------------------------------------
# Root reads the staged archives. Only the new user writes into their home.
for layer in common user host; do
  archive="$SCRIPT_DIR/home-$layer.tar"
  if [[ -f "$archive" ]]; then
    verbose "Applying $layer home configuration for '$USERNAME'."
    run setpriv --reuid "$USERNAME" --regid users --init-groups \
      tar --extract --file=- --directory="/home/$USERNAME" \
      --no-same-owner --same-permissions --no-overwrite-dir < "$archive"
  fi
done

if [[ -f "$SCRIPT_DIR/setup-zsh.sh" ]]; then
  run setpriv --reuid "$USERNAME" --regid users --init-groups \
    env HOME="/home/$USERNAME" USER="$USERNAME" LOGNAME="$USERNAME" bash -s < "$SCRIPT_DIR/setup-zsh.sh"
fi

# Bootstrap the AUR helper as the desktop user after sudo and passwd are set.
if [[ "$HOST" == pc || "$HOST" == nb ]]; then
  if ! pacman -Q yay >/dev/null 2>&1; then
    verbose "Building yay. If sudo asks, enter the new password for '$USERNAME'."
    run setpriv --reuid "$USERNAME" --regid users --init-groups \
      env HOME="/home/$USERNAME" USER="$USERNAME" LOGNAME="$USERNAME" bash -euc '
        build_dir=$(mktemp -d)
        cleanup() { rm -rf -- "$build_dir"; }
        trap cleanup EXIT
        cd "$build_dir"
        git clone https://aur.archlinux.org/yay.git .
        makepkg -si
      '
  fi
fi

# --- ssh hardening -----------------------------------------------------------
# PasswordAuthentication is left commented out for now so you can copy files
# over with a password during initial setup. Uncomment the line (or set it to
# no) once your public key is deployed to lock SSH down to key-only logins.
verbose "Writing SSH drop-in (password login still enabled for initial setup)."
run install -d -m 755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/10-hardening.conf <<'EOF'
# PasswordAuthentication no
PermitRootLogin no
EOF

verbose "Post-chroot setup complete."
verbose "Reminder: SSH password login is still ON. After deploying your key to"
verbose "/home/$USERNAME/.ssh/authorized_keys, uncomment PasswordAuthentication no"
verbose "in /etc/ssh/sshd_config.d/10-hardening.conf and restart sshd."
verbose "plasmalogin.service is enabled; the system boots into the greeter."
