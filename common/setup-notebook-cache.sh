#!/bin/bash
# Configure only the notebook package cache. Also usable on an existing install.
set -euo pipefail
script_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
source "$script_dir/lib.sh"
source "$script_dir/defaults.env"
require_root

config=/etc/pacman.d/home-wifi-cache
dispatcher=/etc/NetworkManager/dispatcher.d
helper=/usr/local/sbin/pacman-home-wifi
install -Dm755 "$script_dir/pacman-home-wifi" "$helper"
install -d -m755 "$config/default" "$dispatcher"/{pre-up.d,pre-down.d}
# Pacman requires at least one readable match for Include, even during rescue
# or early boot when /run is empty. Only the runtime file can enable the cache.
install -m644 /dev/null "$config/default/cache.conf"
printf 'CacheServer = %s\n' "$CACHE_SERVER" > "$config/server"
ln -sfnT /run/pacman-home-wifi "$config/session"
for dir in "$dispatcher" "$dispatcher/pre-up.d" "$dispatcher/pre-down.d"; do
  ln -sfnT "$helper" "$dir/90-pacman-home-wifi"
done
add_cache_server /etc/pacman.conf home-wifi
