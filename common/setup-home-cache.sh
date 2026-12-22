#!/bin/bash
# Configure the installed system's package cache. Also usable on an existing install.
set -euo pipefail
script_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
source "$script_dir/lib.sh"
source "$script_dir/defaults.env"
require_root
# The HOME_CACHE value of the host: transfer puts the cache on the transfer
# VLAN first and runs the route monitor.
[[ $# == 1 && ( $1 == lan || $1 == transfer ) ]] || die "Usage: ${0##*/} lan|transfer"
profile=$1

config=/etc/pacman.d/home-network-cache
dispatcher=/etc/NetworkManager/dispatcher.d
helper=/usr/local/sbin/pacman-home-cache
state=/run/pacman-home-cache
ensure_link() {
  local target=$1 path=$2
  [[ $(readlink -- "$path") == "$target" ]] && return 0
  ln -sT -- "$target" "$path"
}

# Disable any previously active result before changing the verifier or its
# configuration. A pending dispatcher check must not restore its old result.
install -d -m755 "$state"
exec 9>"$state/lock"
flock 9
: > "$state/generation"
empty_cache=$(mktemp "$state/.setup.XXXXXXXX")
chmod 644 "$empty_cache"
mv -fT -- "$empty_cache" "$state/cache.conf"

install -Dm755 "$script_dir/verify-nas-host-key" /usr/local/libexec/pacman-verify-nas-key
install -Dm755 "$script_dir/pacman-home-cache" "$helper"
install -d -m755 "$config/default" "$dispatcher"/{pre-up.d,pre-down.d}
printf 'CacheServer = %s\n' "$CACHE_SERVER" > "$config/server"
if [[ "$profile" == transfer ]]; then
  printf 'CacheServer = %s\n' "$PC_CACHE_SERVER" > "$config/transfer-server"
else
  rm -f -- "$config/transfer-server"
fi
work=$(mktemp -d "$config/.setup.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
# Before enrollment this file contains the static cache list. Successful
# enrollment links it to an empty file so checked mode survives a missing key,
# a reboot with an empty /run, and repeated setup on an existing system.
install -m644 /dev/null "$work/checked.conf"
mv -fT -- "$work/checked.conf" "$config/checked.conf"
# The old enrolled notebook used an empty default plus a saved key. A
# populated regular default is still static if enrollment was interrupted.
if [[ -L "$config/default/cache.conf" || ( ! -s "$config/default/cache.conf" && -s "$config/nas-fingerprint" ) ]]; then
  ln -s ../checked.conf "$work/cache.conf"
else
  {
    if [[ "$profile" == transfer ]]; then cat "$config/transfer-server"; fi
    cat "$config/server"
  } > "$work/cache.conf"
  chmod 644 "$work/cache.conf"
fi
mv -fT -- "$work/cache.conf" "$config/default/cache.conf"
ensure_link "$state" "$config/session"
add_cache_server /etc/pacman.conf home-network
for dir in "$dispatcher" "$dispatcher/pre-up.d" "$dispatcher/pre-down.d"; do
  ensure_link "$helper" "$dir/90-pacman-home-cache"
  # Preserve any local replacement of the previous installer's symlinks.
  old="$dir/90-pacman-home-wifi"
  if [[ $(readlink -- "$old") == /usr/local/sbin/pacman-home-wifi ]]; then
    rm -- "$old"
  fi
done

monitor=pacman-home-cache-monitor.service
if [[ "$profile" == transfer ]]; then
  install -Dm755 "$script_dir/pacman-home-cache-monitor" /usr/local/libexec/pacman-home-cache-monitor
  install -Dm644 "$script_dir/$monitor" "/etc/systemd/system/$monitor"
  systemctl --root=/ enable "$monitor"
elif [[ -f "/etc/systemd/system/$monitor" ]]; then
  systemctl --root=/ disable "$monitor"
else
  exit 0
fi
flock -u 9
# The installer enables the service offline. An existing machine picks up the
# new monitor immediately, including when NetworkManager is already connected.
if [[ ${SYSTEMD_OFFLINE:-0} != 1 && -d /run/systemd/system ]] && ! systemd-detect-virt --chroot; then
  systemctl daemon-reload
  if [[ "$profile" == transfer && -L "$config/default/cache.conf" ]]; then
    systemctl restart "$monitor"
  else
    systemctl stop "$monitor"
  fi
fi
