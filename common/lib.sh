#!/bin/bash
# lib.sh - shared helpers for the Arch install scripts.
# Sourced by 00-pre-chroot.sh and 01-post-chroot.sh; not meant to be executed.

# CACHE_SERVER is provided by defaults.env, sourced by the calling script.
# shellcheck disable=SC2154

verbose() {
  echo -e "\033[1;32m[INFO]\033[0m $1"
}

error_message() {
  echo -e "\033[1;31m[ERROR]\033[0m $1"
}

die() {
  error_message "$1"
  exit 1
}

# Run a plain command, logging it first. The `if !` guard works together with
# `set -e`: without it the shell would exit on failure before we could print
# a useful error message. Not for pipelines or redirections.
run() {
  verbose "Executing: $*"
  if ! "$@"; then
    error_message "Command failed -> $*"
    exit 1
  fi
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    die "This script must be run as root."
  fi
}

require_tools() {
  local tool
  for tool in "$@"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      die "Required tool '$tool' not found. On the live ISO: pacman -Sy $tool"
    fi
  done
}

# Fail early if a variable from the env files is missing (works for arrays too).
require_vars() {
  local var
  for var in "$@"; do
    if ! declare -p "$var" >/dev/null 2>&1; then
      die "Required variable '$var' is not set. Check defaults.env / host env."
    fi
  done
}

# Keep managed entries in sync when retrying or changing the live ISO profile.
add_cache_server() {
  local conf=$1 mode=${2:-static} tmp
  tmp=$(mktemp "${conf}.XXXXXX")
  awk -v shared="$CACHE_SERVER" -v preferred="${PREFERRED_CACHE_SERVER:-}" \
      -v pc="$PC_CACHE_SERVER" -v mode="$mode" '
    BEGIN {
      old_include = "/etc/pacman.d/home-wifi-cache/*/cache.conf"
      home_include = "/etc/pacman.d/home-network-cache/*/cache.conf"
    }
    function value(line) {
      sub(/^[^=]*=[[:blank:]]*/, "", line)
      sub(/[[:blank:]]+$/, "", line)
      return line
    }
    /^[[:blank:]]*\[/ {
      managed = /^[[:blank:]]*\[(core|extra)\][[:blank:]]*$/ ||
                ((preferred != "" || mode != "static") && /^[[:blank:]]*\[multilib\][[:blank:]]*$/)
      print
      if (managed && mode == "home-network") print "Include = " home_include
      if (managed && (mode == "static" || mode == "install")) {
        if (mode == "static" && preferred != "" && preferred != shared) print "CacheServer = " preferred
        print "CacheServer = " shared
      }
      next
    }
    managed && /^[[:blank:]]*Include[[:blank:]]*=/ {
      path = value($0)
      if (path == old_include || path == home_include) next
    }
    managed && /^[[:blank:]]*CacheServer[[:blank:]]*=/ {
      url = value($0)
      if (url == shared || url == preferred || (mode != "static" && url == pc)) next
    }
    { print }
  ' "$conf" > "$tmp"
  chmod --reference="$conf" "$tmp"
  mv -f -- "$tmp" "$conf"
}

check_install_disk() {
  local disk=$1
  [[ "$disk" =~ ^/dev/nvme[0-9]+n[0-9]+$ && -b "$disk" ]] ||
    die "Select a whole NVMe namespace."
  # Refuse mounted filesystems, swap, read-only media and active device-mapper
  # holders. A wiped namespace can have no partition nodes yet.
  if ! lsblk --json --tree -o NAME,TYPE,RO,MOUNTPOINTS "$disk" |
    jq -e '[.. | objects | select(has("type"))] |
      length > 0 and all(.[]; (.type == "disk" or .type == "part") and
      (.ro == false or .ro == 0) and all(.mountpoints[]?; . == null))' >/dev/null; then
    die "Disk $disk is busy, read-only or could not be inspected."
  fi
}

check_confirmed_disk() {
  local disk=$1 expected_seq=$2
  check_install_disk "$disk"
  [[ "$(cat "/sys/class/block/${disk##*/}/diskseq")" == "$expected_seq" ]] ||
    die "The disk at $disk changed after confirmation."
}

firmware_has_loader() {
  LC_ALL=C awk -v uuid="$1" '
    /^BootOrder:/ { order = "," tolower($2) "," }
    /^Boot[[:xdigit:]]{4}\*/ {
      line = tolower($0)
      if (index(line, ",gpt," tolower(uuid) ",") &&
          line ~ /\\efi\\systemd\\systemd-bootx64\.efi([)[:space:]]|$)/)
        entry[tolower(substr($1, 5, 4))] = 1
    }
    END {
      for (id in entry) if (index(order, "," id ",")) exit 0
      exit 1
    }
  '
}
