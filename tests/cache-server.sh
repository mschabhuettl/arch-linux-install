#!/bin/bash
set -euo pipefail
# Check how add_cache_server rewrites pacman.conf in each mode.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
# shellcheck source=../common/defaults.env
source "$common/defaults.env"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
conf="$work/pacman.conf"

cat > "$conf" <<'EOF'
[options]
HoldPkg = pacman glibc

[core]
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist

#[multilib-testing]
#Include = /etc/pacman.d/mirrorlist

[multilib]
Include = /etc/pacman.d/mirrorlist
EOF
chmod 640 "$conf"

# Static mode, as on hosts without the home cache: core and extra only.
cat > "$work/static" <<'EOF'
[options]
HoldPkg = pacman glibc

[core]
CacheServer = http://192.168.112.103:9129/repo/archlinux/$repo/os/$arch
Include = /etc/pacman.d/mirrorlist

[extra]
CacheServer = http://192.168.112.103:9129/repo/archlinux/$repo/os/$arch
Include = /etc/pacman.d/mirrorlist

#[multilib-testing]
#Include = /etc/pacman.d/mirrorlist

[multilib]
Include = /etc/pacman.d/mirrorlist
EOF

# Installation of pc and nb: the shared cache also serves multilib.
cat > "$work/install" <<'EOF'
[options]
HoldPkg = pacman glibc

[core]
CacheServer = http://192.168.112.103:9129/repo/archlinux/$repo/os/$arch
Include = /etc/pacman.d/mirrorlist

[extra]
CacheServer = http://192.168.112.103:9129/repo/archlinux/$repo/os/$arch
Include = /etc/pacman.d/mirrorlist

#[multilib-testing]
#Include = /etc/pacman.d/mirrorlist

[multilib]
CacheServer = http://192.168.112.103:9129/repo/archlinux/$repo/os/$arch
Include = /etc/pacman.d/mirrorlist
EOF

# The installed system: the checked include replaces the direct entries.
cat > "$work/home-network" <<'EOF'
[options]
HoldPkg = pacman glibc

[core]
Include = /etc/pacman.d/home-network-cache/*/cache.conf
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/home-network-cache/*/cache.conf
Include = /etc/pacman.d/mirrorlist

#[multilib-testing]
#Include = /etc/pacman.d/mirrorlist

[multilib]
Include = /etc/pacman.d/home-network-cache/*/cache.conf
Include = /etc/pacman.d/mirrorlist
EOF

# expect MODE runs add_cache_server twice, which must give the same file as
# once, and compares the result with the expected file for MODE.
expect() {
  add_cache_server "$conf" "$1"
  cp "$conf" "$work/once"
  add_cache_server "$conf" "$1"
  cmp -s "$conf" "$work/once" || { echo "$1: a second run changed the file" >&2; exit 1; }
  diff -u "$work/$1" "$conf" || { echo "$1: unexpected pacman.conf" >&2; exit 1; }
}

expect static
expect install
# The include of the old installer and a transfer cache line written by hand
# must also go when switching to the checked include.
sed -i -e "/^\[core\]$/a CacheServer = $PC_CACHE_SERVER" \
  -e '/^\[extra\]$/a Include = /etc/pacman.d/home-wifi-cache/*/cache.conf' "$conf"
expect home-network
# Retrying the installation from the installed system.
expect install

[[ $(stat -c %a "$conf") == 640 ]] || { echo 'add_cache_server changed the file mode' >&2; exit 1; }
