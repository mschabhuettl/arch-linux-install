#!/bin/bash
#
# preflight.sh - check what an installation needs from outside this
# repository. It changes nothing on the machine.
#
# Usage: ./common/preflight.sh <host>        (host: pc | nb | ...)
#
# 00-pre-chroot.sh runs it before the first disk prompt, because every later
# error stops the installation, some of them only in the chroot. CI runs it
# for all hosts once a week. It checks that
# - pacman resolves every package of pacstrap and of the chroot transaction,
#   and none of them conflicts with another,
# - the AUR has yay and every package in AUR_PKGS,
# - Oh My Zsh still has its installer, the plugins=(git) line that
#   setup-zsh.sh replaces and every plugin in that script's list.
# It reports all problems it finds, not only the first.

# Variables referenced below are assigned in the sourced env files.
# shellcheck disable=SC2154
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=defaults.env
source "$SCRIPT_DIR/defaults.env"

if [[ $# -ne 1 ]]; then
  echo "usage: ${0##*/} <host>" >&2
  exit 1
fi
HOST="$1"
HOST_ENV="$REPO_DIR/hosts/$HOST.env"
if [[ ! -f "$HOST_ENV" ]]; then
  die "Unknown host '$HOST' ($HOST_ENV not found)."
fi
# shellcheck source=/dev/null
source "$HOST_ENV"

validate_profile || die "The settings of host '$HOST' are invalid. Nothing on this machine was changed."
resolve_host_settings
require_tools pacman pacman-conf curl jq

pacman_conf=/etc/pacman.conf
aur_rpc=https://aur.archlinux.org/rpc/v5/info
omz_raw=https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# pacman downloads the databases as its unprivileged DownloadUser.
chmod 755 "$work"

# Resolve the packages against freshly downloaded databases in a private
# directory. This leaves the databases of the running system alone, where a
# refresh without an upgrade would invite partial upgrades.
check_repo_packages() {
  local conf="$work/pacman.conf" db="$work/db"
  local -a pkgs=("${HOST_PACSTRAP_PKGS[@]}" "${HOST_CHROOT_PKGS[@]}")
  local -a pacman_cmd=(pacman --config "$conf" --dbpath "$db" --logfile /dev/null)
  verbose "Preflight: resolving ${#pkgs[@]} repository packages."
  # The live ISO has no multilib repository. Enable it in a copy, under the
  # same condition as 01-post-chroot.sh does in the new system.
  cp -- "$pacman_conf" "$conf" || return 1
  mkdir -- "$db" || return 1
  if [[ "$GAMING" == 1 ]]; then
    enable_multilib "$conf" || return 1
  fi
  if ! "${pacman_cmd[@]}" -Sy > "$work/pacman.log" 2>&1; then
    error_message "Preflight: cannot download the package databases:"
    cat -- "$work/pacman.log" >&2
    return 1
  fi
  # --print resolves the targets and their dependencies without installing.
  if ! "${pacman_cmd[@]}" -Sp --noconfirm --print-format '%n' -- "${pkgs[@]}" \
    > /dev/null 2> "$work/pacman.log"; then
    error_message "Preflight: pacman cannot resolve the repository packages:"
    cat -- "$work/pacman.log" >&2
    return 1
  fi
  # --print does not look for conflicts between the packages. Run the
  # transaction itself into an empty root, with a download command that
  # fails: pacman then stops after its conflict check and installs nothing.
  mkdir -- "$work/root" "$work/cache" || return 1
  sed '0,/^\[options\]$/s//[options]\nXferCommand = \/usr\/bin\/false/' "$conf" > "$work/trial.conf" || return 1
  LC_ALL=C "${pacman_cmd[@]}" --config "$work/trial.conf" --root "$work/root" --cachedir "$work/cache" \
    -S --noconfirm -- "${pkgs[@]}" > "$work/pacman.log" 2>&1 < /dev/null || true
  if ! grep -q '^:: Proceed with installation?' "$work/pacman.log"; then
    error_message "Preflight: pacman cannot install the repository packages together:"
    sed -n '/^error/,$p' -- "$work/pacman.log" >&2
    return 1
  fi
  # A question about providers is answered with Enter during the installation,
  # which takes whatever pacman lists first.
  if grep -q '^:: There are [0-9]* providers available' "$work/pacman.log"; then
    error_message "Preflight: pacman would ask which of several packages to take. Name the wanted one in the package lists:"
    grep -A 2 '^:: There are [0-9]* providers available' -- "$work/pacman.log" | cut -c 1-200 >&2
    return 1
  fi
}

check_aur_packages() {
  local pkg reply missing
  local -a pkgs query=()
  (( ${#AUR_PKGS[@]} )) || return 0
  # 01-post-chroot.sh builds yay from the AUR before it installs the others.
  pkgs=(yay "${AUR_PKGS[@]}")
  verbose "Preflight: looking up ${#pkgs[@]} AUR packages."
  for pkg in "${pkgs[@]}"; do
    query+=(--data-urlencode "arg[]=$pkg")
  done
  if ! reply=$(curl -fsS --max-time 60 --get "${query[@]}" "$aur_rpc"); then
    error_message "Preflight: cannot query the AUR at $aur_rpc."
    return 1
  fi
  if ! missing=$(jq -er 'select(.type == "multiinfo") |
      $ARGS.positional - [.results[].Name] | join(" ")' --args "${pkgs[@]}" <<< "$reply"); then
    error_message "Preflight: unexpected answer from the AUR: ${reply:0:200}"
    return 1
  fi
  if [[ -n "$missing" ]]; then
    error_message "Preflight: not in the AUR: $missing"
    return 1
  fi
}

check_oh_my_zsh() {
  local template plugin file status url seen=0 result=0
  local -a files=(tools/install.sh) requests=()
  # 00-pre-chroot.sh stages setup-zsh.sh only for these users.
  personal_user || return 0
  verbose "Preflight: checking the Oh My Zsh installer, template and plugins."
  if ! template=$(curl -fsSL --max-time 60 "$omz_raw/templates/zshrc.zsh-template"); then
    error_message "Preflight: cannot download the Oh My Zsh template from $omz_raw."
    return 1
  fi
  if ! grep -qx 'plugins=(git)' <<< "$template"; then
    error_message "Preflight: the Oh My Zsh template has no plugins=(git) line, which setup-zsh.sh replaces."
    result=1
  fi
  while IFS= read -r plugin; do
    files+=("plugins/$plugin/$plugin.plugin.zsh")
  done < <(bash "$SCRIPT_DIR/setup-zsh.sh" --list-omz-plugins)
  if (( ${#files[@]} == 1 )); then
    error_message "Preflight: setup-zsh.sh lists no Oh My Zsh plugins."
    return 1
  fi
  for file in "${files[@]}"; do
    requests+=(-o /dev/null "$omz_raw/$file")
  done
  # One HEAD request per file. curl prints the status and the URL of each.
  while read -r status url; do
    seen=$(( seen + 1 ))
    if [[ "$status" != 200 ]]; then
      error_message "Preflight: Oh My Zsh does not serve ${url#"$omz_raw/"} (HTTP status $status)."
      result=1
    fi
  done < <(curl -sSI --parallel --max-time 60 \
    -w '%{http_code} %{url_effective}\n' "${requests[@]}")
  if (( seen != ${#files[@]} )); then
    error_message "Preflight: checked only $seen of ${#files[@]} Oh My Zsh files."
    result=1
  fi
  return "$result"
}

verbose "Preflight for host '$HOST': packages in the repositories and the AUR, and the Oh My Zsh files."
failed=0
check_repo_packages || failed=1
check_aur_packages || failed=1
check_oh_my_zsh || failed=1
if (( failed )); then
  die "Preflight failed for host '$HOST'. No disk was touched."
fi
verbose "Preflight passed for host '$HOST'."
