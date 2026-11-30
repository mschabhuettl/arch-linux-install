#!/bin/bash
# Configure only the notebook package cache. Also usable on an existing install.
set -euo pipefail
script_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
source "$script_dir/lib.sh"
source "$script_dir/defaults.env"
require_root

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
# Pacman requires at least one readable match for Include, even during rescue
# or early boot when /run is empty. Only the runtime file can enable the cache.
if [[ ! -f "$config/default/cache.conf" || -s "$config/default/cache.conf" ]]; then
  install -m644 /dev/null "$config/default/cache.conf"
fi
printf 'CacheServer = %s\n' "$CACHE_SERVER" > "$config/server"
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
