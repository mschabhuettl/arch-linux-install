#!/usr/bin/env bash
# Run in the installer checkout before invoking 00-pre-chroot.sh.
set -euo pipefail
if [[ $# != 2 ]]; then
  echo "Usage: $0 {pc|nb} <config-archive.tar.gz>" >&2
  exit 2
fi
case "$1" in
  pc) name=PC-Matthias ;;
  nb) name=NB-Matthias ;;
  *) echo "Unknown display profile: $1" >&2; exit 2 ;;
esac
repo=$(cd "$(dirname "$0")/.." && pwd)
dest="$repo/home/hosts/$1/.config/kwinoutputconfig.json"
tmp=$(mktemp)
trap 'rm -f -- "$tmp"' EXIT
tar -xzOf "$2" --wildcards --no-wildcards-match-slash "arch-config-$name.*/config/kwinoutputconfig.json" > "$tmp"
jq -se 'length == 1 and (.[0] | type == "array" and length > 0)' "$tmp" >/dev/null
install -Dm600 -- "$tmp" "$dest"
printf 'Staged the local display layout for %s.\n' "$name"
