#!/usr/bin/env bash
# Run as the installed desktop user. Output stays local until reviewed.
set -euo pipefail
if (( EUID == 0 )); then
  echo "Run this as your desktop user so the correct home directory is selected." >&2
  exit 1
fi

if (( $# > 1 )) || { (( $# == 1 )) && [[ $1 != --downloads ]]; }; then
  echo "Usage: ${0##*/} [--downloads]" >&2
  exit 2
fi

umask 077
shopt -s nullglob
config=${XDG_CONFIG_HOME:-"$HOME/.config"}
data=${XDG_DATA_HOME:-"$HOME/.local/share"}
zdir=${ZDOTDIR:-"$HOME"}
node_name=$(uname -n)
out=$(mktemp -d "$HOME/arch-config-${node_name%%.*}.XXXXXXXX")
mkdir -p "$out/inventory"

# Store copies of readable regular files for review, never execute their contents.
copy_file() {
  local src=$1 dest=$2
  if [[ -f "$src" && -r "$src" ]]; then
    install -Dm600 -- "$src" "$out/$dest"
  fi
}

for name in .zshrc .zprofile .p10k.zsh; do
  copy_file "$zdir/$name" "shell/$name"
done

for name in kdeglobals kglobalshortcutsrc kxkbrc plasma-localerc kwinrc \
    kwinrulesrc kwinoutputconfig.json plasmashellrc plasma-org.kde.plasma.desktop-appletsrc \
    powermanagementprofilesrc powerdevilrc kscreenlockerrc baloofilerc \
    konsolerc dolphinrc breezerc kcminputrc \
    MangoHud/MangoHud.conf gamemode.ini; do
  copy_file "$config/$name" "config/$name"
done
for src in "$data"/konsole/*.{profile,colorscheme,keytab}; do
  copy_file "$src" "data/konsole/${src##*/}"
done
for src in "$config"/pulse/*.{pa,conf} "$config"/pulse/*.conf.d/*.conf \
    "$config"/pulse/*.pa.d/*.pa "$config"/systemd/user/{pulseaudio,kde-baloo}.service.d/*.conf; do
  copy_file "$src" "config/${src#"$config"/}"
done
for src in /etc/{makepkg.conf,mkinitcpio.conf,plymouth/plymouthd.conf} \
    /etc/{makepkg.conf.d,mkinitcpio.conf.d}/*.conf \
    /etc/sysctl.d/{75-kernelsplitlock,80-gamecompatibility}.conf \
    /etc/modprobe.d/{amd-sev,kvm-amd,no-iwlwifi}.conf \
    /etc/pulse/*.{pa,conf} /etc/pulse/*.conf.d/*.conf /etc/pulse/*.pa.d/*.pa; do
  copy_file "$src" "${src#/}"
done

# Optional runtime information. Offline user services and absent tools are normal.
capture() {
  local name=$1
  shift
  if command -v "$1" >/dev/null && timeout 10 "$@" > "$out/inventory/$name" 2>/dev/null; then
    return
  fi
  rm -f -- "$out/inventory/$name"
}
capture packages-native.txt pacman -Qqen
capture packages-foreign.txt pacman -Qqem
capture user-services.txt systemctl --user list-unit-files --state=enabled,masked --no-pager --no-legend
capture system-services.txt systemctl list-unit-files --state=enabled,masked --no-pager --no-legend
capture audio-sinks.txt pactl list short sinks
capture default-sink.txt pactl get-default-sink
capture tuned-profile.txt tuned-adm active
capture power-profile.txt powerprofilesctl get
if [[ -d "$config" ]]; then
  find "$config" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort > "$out/inventory/config-names.txt"
fi

# Keep contents of host-specific storage, networking and credential-bearing
# configuration on the machine. Record only the presence of relevant paths.
for src in /etc/{fstab,crypttab,environment,pacman.conf} \
    /etc/libvirt/qemu.conf "$config"/libvirt/{qemu,libvirt}.conf \
    "$config/winapps/winapps.conf" "$HOME/.ssh/config"; do
  if [[ -f "$src" ]]; then
    printf '%s\n' "${src/#"$HOME"/\~}"
  fi
done > "$out/inventory/review-separately.txt"

if [[ ${1:-} == --downloads ]]; then
  mkdir -p -- "$HOME/Downloads"
  archive=$(mktemp --suffix=.tar.gz "$HOME/Downloads/arch-config-${node_name%%.*}.XXXXXXXX")
  if tar -C "$HOME" -czf "$archive" "${out##*/}"; then
    printf 'Archive: %s\n' "$archive"
    exit 0
  fi
  rm -f -- "$archive"
  exit 1
fi

printf 'Review the files in %s and remove private values or unwanted files.\n' "$out"
printf 'After review, create the archive with:\n  tar -C %q -czf %q %q\n' \
  "$HOME" "$out.tar.gz" "${out##*/}"
