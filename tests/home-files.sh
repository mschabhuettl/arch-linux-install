#!/bin/bash
set -euo pipefail
# The home files of the user reach the installed system through two tar
# commands: 00-pre-chroot.sh packs them, 01-post-chroot.sh unpacks them. Run
# both on the files of each host's user and check what arrives.

repo="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
# shellcheck source=lib/blocks.sh
source "$(dirname "$0")/lib/blocks.sh"

# The commands as the installer has them.
# shellcheck disable=SC2016,SC1003 # The lines as they stand in the scripts.
{
  grep -Fxq '    run tar --create --file="$STAGE_DIR/home-$layer.tar" --mode='\''go-rwx'\'' \' "$repo/common/00-pre-chroot.sh" &&
    grep -Fxq '      --directory="$source_dir" .' "$repo/common/00-pre-chroot.sh" &&
    grep -Fxq '    user)   source_dir="$REPO_DIR/home/users/$USERNAME" ;;' "$repo/common/00-pre-chroot.sh"
} || fail '00-pre-chroot.sh packs the home files in another way'
# shellcheck disable=SC2016,SC1003
{
  grep -Fxq '      tar --extract --file=- --directory="/home/$USERNAME" \' "$repo/common/01-post-chroot.sh" &&
    grep -Fxq '      --no-same-owner --same-permissions --no-overwrite-dir < "$archive"' "$repo/common/01-post-chroot.sh"
} || fail '01-post-chroot.sh unpacks the home files in another way'
# Both run for the files of the user whenever these exist: inside the loop
# over the two layers and its check that the layer is there, nothing else.
# shellcheck disable=SC2016,SC1003
{
  at=$(grep -n -Fx '    run tar --create --file="$STAGE_DIR/home-$layer.tar" --mode='\''go-rwx'\'' \' "$repo/common/00-pre-chroot.sh" | cut -d: -f1)
  inside_block "$repo/common/00-pre-chroot.sh" "$at" 'the packing of the home files' \
    $'for layer in common user; do\nif [[ -d "$source_dir" ]]; then'
  at=$(grep -n -Fx '      tar --extract --file=- --directory="/home/$USERNAME" \' "$repo/common/01-post-chroot.sh" | cut -d: -f1)
  inside_block "$repo/common/01-post-chroot.sh" "$at" 'the unpacking of the home files' \
    $'for layer in common user; do\nif [[ -f "$archive" ]]; then'
}

# nee gets the files of mss, for the home and for /etc: one tree for both.
for tree in home system; do
  [[ -L $repo/$tree/users/nee && $(readlink "$repo/$tree/users/nee") == mss ]] ||
    fail "$tree/users/nee is no link to the files of mss"
done
# So nothing in that tree may name a person or hold a key. The Git identity
# comes from the prompt of the installer.
if grep -r -n -i -E '^\[user\]|email|signingkey|PRIVATE KEY' "$repo/home/users/mss" "$repo/system/users/mss"; then
  fail 'the shared files of the users name a person or hold a key'
fi
[[ -z $(find "$repo/home/users/mss" -name '.ssh' -o -name '*.pub' -o -name 'id_*') ]] ||
  fail 'the shared files of the users hold SSH keys'

for host in pc nb nb-nee; do
  user=$(
    # shellcheck source=../common/defaults.env
    source "$repo/common/defaults.env"
    # shellcheck source=/dev/null
    source "$repo/hosts/$host.env"
    echo "$USERNAME"
  )
  home="$work/$host"
  mkdir "$home"
  tar --create --file="$work/$host.tar" --mode='go-rwx' --directory="$repo/home/users/$user" .
  tar --extract --file=- --directory="$home" --no-same-owner --same-permissions --no-overwrite-dir < "$work/$host.tar"

  # KDE starts start-pulseaudio-x11 from /etc/xdg/autostart as this unit. A
  # link to /dev/null in the user's unit directory masks it.
  # Every host gets the same home files, whoever its user is.
  [[ $host == pc ]] || diff -r --no-dereference "$work/pc" "$home" > /dev/null ||
    fail "$host: the home files of $user differ from those of pc"
  [[ -L $home/.config/systemd/user/sockets.target.wants/ssh-agent.socket && -f $home/.zprofile &&
    -f $home/.config/konsolerc && -f $home/.config/git/config ]] ||
    fail "$host: $user lacks the SSH agent link, .zprofile, the Konsole profile or the Git settings"

  mask="$home/.config/systemd/user/app-pulseaudio@autostart.service"
  [[ -L $mask && $(readlink "$mask") == /dev/null ]] ||
    fail "$host: the autostart of PulseAudio is not masked for $user"
  # The drop-in of the PulseAudio service itself is still there.
  [[ -f $home/.config/systemd/user/pulseaudio.service.d/90-gstreamer-audio.conf ]] ||
    fail "$host: the drop-in of pulseaudio.service is missing for $user"

  # yay answers its questions itself: it cleans every build directory, shows
  # no diff of a PKGBUILD and keeps the build dependencies.
  [[ $(jq -c -S . "$home/.config/yay/config.json") == '{"answerclean":"All","answerdiff":"None","removemake":"no"}' ]] ||
    fail "$host: unexpected yay settings for $user: $(jq -c -S . "$home/.config/yay/config.json")"
done
