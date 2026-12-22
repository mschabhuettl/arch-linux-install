#!/bin/bash
set -euo pipefail
# Check validate_profile: the three host profiles pass, and each kind of
# mistake in a profile is reported before any disk is erased.

repo="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
# shellcheck source=lib/blocks.sh
source "$(dirname "$0")/lib/blocks.sh"

# validate HOST [CHANGE] validates the profile of a host after applying
# CHANGE to its values. A subshell keeps the profiles apart.
validate() (
  HOST=$1
  # shellcheck source=../common/lib.sh
  source "$repo/common/lib.sh"
  # shellcheck source=../common/defaults.env
  source "$repo/common/defaults.env"
  # shellcheck source=/dev/null
  source "$repo/hosts/$HOST.env"
  eval "${2:-}"
  validate_profile
)

for host in pc nb nb-nee; do
  output=$(validate "$host" 2>&1) || fail "$host: the profile was rejected: $output"
  [[ -z $output ]] || fail "$host: unexpected output: $output"
done

# The login screen and the desktop use the same keyboard layout.
(
  source "$repo/common/defaults.env"
  keyboard="$repo/home/common/.config/kxkbrc"
  [[ ${X11_LAYOUT:-} == "$(sed -n 's/^LayoutList=//p' "$keyboard")" ]] ||
    fail 'X11_LAYOUT does not match kxkbrc'
  [[ ${X11_VARIANT:-} == "$(sed -n 's/^VariantList=//p' "$keyboard")" ]] ||
    fail 'X11_VARIANT does not match kxkbrc'
)

# rejects CHANGE MESSAGE: the changed notebook profile fails with MESSAGE.
rejects() {
  local output
  if output=$(validate nb "$1" 2>&1); then
    fail "accepted: $1"
  fi
  [[ $output == *"$2"* ]] || fail "$1: expected '$2', got: $output"
}

# Values that are set but empty or misspelled.
rejects 'HOSTNAME=""' "Invalid HOSTNAME ''"
rejects 'HOSTNAME="-nb"' "Invalid HOSTNAME '-nb'"
rejects 'HOSTNAME="my host"' "Invalid HOSTNAME 'my host'"
rejects 'GAMING=yes' "Invalid GAMING 'yes'"
rejects 'GAMING=""' "Invalid GAMING ''"
rejects 'UCODE=arm' "Invalid UCODE 'arm'"
rejects 'GPU=matrox' "Invalid GPU 'matrox'"
rejects 'TIMESYNC=sundial' "Invalid TIMESYNC 'sundial'"
rejects 'POWER=solar' "Invalid POWER 'solar'"
rejects 'USERNAME=""' "Invalid USERNAME ''"
rejects 'USERNAME=Mss' "Invalid USERNAME 'Mss'"
rejects 'USERNAME=root' 'USERNAME must not be root'
rejects 'USER_UID=abc' "Invalid USER_UID 'abc'"
rejects 'SWAP_SIZE=64' "Invalid SWAP_SIZE '64'"
rejects 'ROOT_SIZE=512GB' "Invalid ROOT_SIZE '512GB'"
rejects 'ROOT_SIZE=""' "Invalid ROOT_SIZE ''"
rejects 'HOME_MIN_SIZE=16GB' "Invalid HOME_MIN_SIZE '16GB'"
rejects 'HOME_MIN_SIZE=""' "Invalid HOME_MIN_SIZE ''"
rejects 'HOME_MIN_SIZE=0G' "Invalid HOME_MIN_SIZE '0G'"
rejects 'unset HOME_MIN_SIZE' 'HOME_MIN_SIZE is not set'
rejects 'unset HOME_MIN_SIZE; HOME_MIN_SIZE=(16G)' 'HOME_MIN_SIZE must be a single value'
rejects 'VG_NAME=""' "Invalid VG_NAME ''"
rejects 'KEYMAP=""' "Invalid KEYMAP ''"
for var in X11_LAYOUT X11_VARIANT; do
  rejects "$var=\"\"" "Invalid $var ''"
  rejects "$var='bad value'" "Invalid $var 'bad value'"
  rejects "unset $var" "$var is not set"
  rejects "unset $var; $var=(at)" "$var must be a single value"
done
rejects 'TIMEZONE="Europe/Wien"' "Unknown TIMEZONE 'Europe/Wien'"
rejects 'TIMEZONE="../etc"' "Invalid TIMEZONE '../etc'"
rejects 'CACHE_SERVER=""' "Invalid CACHE_SERVER ''"
rejects 'PC_CACHE_SERVER=""' "Invalid PC_CACHE_SERVER ''"
rejects 'REFLECTOR_COUNTRIES=""' "Invalid REFLECTOR_COUNTRIES ''"
rejects 'SANITIZE_TIMEOUT=soon' "Invalid SANITIZE_TIMEOUT 'soon'"
rejects 'CMDLINE_EXTRA=$'\''quiet\nsplash'\' 'Invalid CMDLINE_EXTRA'
# Values that only 01-post-chroot.sh reads, after the disks are erased.
rejects 'unset MODULES_EXTRA' 'MODULES_EXTRA is not set'
rejects 'unset CMDLINE_EXTRA' 'CMDLINE_EXTRA is not set'
rejects 'unset GEN_LOCALES' 'GEN_LOCALES is not set'
rejects 'LOCALE_LANG=de_DE.UTF-8' "LOCALE_LANG 'de_DE.UTF-8' is not in GEN_LOCALES"
rejects 'LOCALE_LANG=en_US' "Invalid LOCALE_LANG 'en_US'"
rejects 'GEN_LOCALES=()' 'GEN_LOCALES must not be empty'
rejects 'GEN_LOCALES=(en_US.UTF-8 de_AT)' "Invalid item 'de_AT' in GEN_LOCALES"
# Lists written as one string, and items that are no package or module names.
rejects 'unset EXTRA_PKGS; EXTRA_PKGS="jq nmap"' 'EXTRA_PKGS must be an array'
rejects 'unset MODULES_EXTRA; MODULES_EXTRA=atlantic' 'MODULES_EXTRA must be an array'
rejects 'unset HOSTNAME; HOSTNAME=(a b)' 'HOSTNAME must be a single value'
rejects 'EXTRA_PKGS=("jq nmap")' "Invalid item 'jq nmap' in EXTRA_PKGS"
rejects 'AUR_PKGS=(yay "")' "Invalid item '' in AUR_PKGS"
rejects 'MODULES_EXTRA=("atlantic,igc")' "Invalid item 'atlantic,igc' in MODULES_EXTRA"
rejects 'PACSTRAP_PKGS=()' 'PACSTRAP_PKGS must not be empty'
rejects 'unset COMMON_PKGS' 'COMMON_PKGS is not set'
# The switches for Secure Boot, the boot splash and the home cache.
rejects 'SECURE_BOOT=yes' "Invalid SECURE_BOOT 'yes'"
rejects 'PLYMOUTH=""' "Invalid PLYMOUTH ''"
rejects 'HOME_CACHE=pc' "Invalid HOME_CACHE 'pc'"
rejects 'HOME_CACHE=""' "Invalid HOME_CACHE ''"
rejects 'unset EXTRA_GROUPS; EXTRA_GROUPS=uucp' 'EXTRA_GROUPS must be an array'
rejects 'EXTRA_GROUPS=("uucp,kvm")' "Invalid item 'uucp,kvm' in EXTRA_GROUPS"
# The theme of the boot splash comes from the AUR.
rejects 'AUR_PKGS=(yay)' 'PLYMOUTH=1 needs plymouth-theme-arch-os in AUR_PKGS'

# defaults.env gives these switches no value: a host env that leaves one out
# is refused, so that a new host does not stay without Secure Boot unnoticed.
for switch in SECURE_BOOT PLYMOUTH HOME_CACHE EXTRA_GROUPS; do
  grep -v "^$switch=" "$repo/hosts/nb.env" > "$work/without.env"
  cmp -s "$repo/hosts/nb.env" "$work/without.env" && fail "hosts/nb.env does not set $switch"
  if output=$(
    HOST=without
    # shellcheck source=../common/lib.sh
    source "$repo/common/lib.sh"
    # shellcheck source=../common/defaults.env
    source "$repo/common/defaults.env"
    # shellcheck source=/dev/null
    source "$work/without.env"
    validate_profile 2>&1
  ); then
    fail "a host env without $switch was accepted"
  fi
  [[ $output == *"$switch is not set"* ]] || fail "without $switch: unexpected message: $output"
done

# pc and nb create mss with the UID 1000 and nb-nee creates nee with 1001,
# which are the owners of the files on the NAS, and the chroot part hands
# that number to useradd.
for host in pc nb nb-nee; do
  expected='mss 1000'
  [[ $host != nb-nee ]] || expected='nee 1001'
  identity=$(
    # shellcheck source=../common/defaults.env
    source "$repo/common/defaults.env"
    # shellcheck source=/dev/null
    source "$repo/hosts/$host.env"
    echo "$USERNAME ${USER_UID:-}"
  )
  [[ $identity == "$expected" ]] || fail "$host: the user and its UID are '$identity', expected '$expected'"
done
# Both users get the personal setup, another user does not: the Git identity
# prompt, Oh My Zsh and its check in the preflight hang on this one function.
for user in mss nee; do
  (USERNAME=$user; HOST=x; source "$repo/common/lib.sh"; personal_user) || fail "$user does not get the personal setup"
done
if (USERNAME=guest; HOST=x; source "$repo/common/lib.sh"; personal_user); then
  fail 'a user without files of their own gets the personal setup'
fi
# shellcheck disable=SC2016 # The lines as they stand in the scripts.
{
  grep -Fxq 'if personal_user; then' "$repo/common/00-pre-chroot.sh" &&
    grep -Fq 'run install -m 600 "$SCRIPT_DIR/setup-zsh.sh" "$STAGE_DIR/setup-zsh.sh"' \
      <<< "$(grep -A1 -Fx 'if personal_user; then' "$repo/common/00-pre-chroot.sh")"
} || fail '00-pre-chroot.sh does not stage the zsh setup for the personal users'
# shellcheck disable=SC2016
grep -Fq 'read -r -p "Git commit author name for $USERNAME' \
  <<< "$(grep -A3 -Fx 'if personal_user; then' "$repo/common/01-post-chroot.sh")" ||
  fail '01-post-chroot.sh does not ask the personal users for the Git identity'
grep -Fxq '  personal_user || return 0' "$repo/common/preflight.sh" ||
  fail 'the preflight does not check Oh My Zsh for the personal users'
# shellcheck disable=SC2016
if grep -n -E 'USERNAME"? == ' "$repo"/common/*.sh | grep -v -e 'lib.sh:.*== mss || \$USERNAME == nee' -e '== root'; then
  fail 'a script compares the user name outside personal_user'
fi

post="$repo/common/01-post-chroot.sh"
# shellcheck disable=SC2016 # The lines as they stand in the script.
{
  uid=$(grep -n -x -F '  useradd_args+=(-u "$USER_UID")' "$post" | cut -d: -f1) || true
  [[ $uid =~ ^[0-9]+$ ]] || fail '01-post-chroot.sh does not hand the UID to useradd'
  inside_block "$post" "$uid" 'the UID for useradd' 'if [[ -n "${USER_UID:-}" ]]; then'
  created=$(grep -n -x -F 'run useradd "${useradd_args[@]}" "$USERNAME"' "$post" | cut -d: -f1) || true
  [[ $created =~ ^[0-9]+$ ]] || fail '01-post-chroot.sh does not create the user with these arguments'
  top_level "$post" "$created" 'the creation of the user'
}
(( uid < created )) || fail 'the UID is added after the user is created'

# Values that may be empty.
validate nb 'CMDLINE_EXTRA=""; USER_UID=""; MODULES_EXTRA=(); EXTRA_PKGS=(); AUR_PKGS=(); PLYMOUTH=0; GAMING_PKGS=(); EXTRA_GROUPS=()' ||
  fail 'empty optional values were rejected'
validate nb 'USER_UID=1000; CMDLINE_EXTRA="kvm.enable_virt_at_load=0 mitigations=auto"' ||
  fail 'a UID and kernel options were rejected'

# All problems are reported at once.
output=$(validate nb 'HOSTNAME=""; GAMING=yes; unset MODULES_EXTRA' 2>&1) && fail 'accepted three mistakes'
for message in "Invalid HOSTNAME ''" "Invalid GAMING 'yes'" 'MODULES_EXTRA is not set'; do
  [[ $output == *"$message"* ]] || fail "missing among several problems: $message"
done

# The installer validates before it asks for a disk, and the chroot part
# validates the staged settings again.
pre="$repo/common/00-pre-chroot.sh"
validated=$(grep -n -x -F "validate_profile || die \"The settings of host '\$HOST' are invalid. Nothing on this machine was changed.\"" "$pre" |
  cut -d: -f1) || true
[[ $validated =~ ^[0-9]+$ ]] || fail '00-pre-chroot.sh does not stop on an invalid profile'
top_level "$pre" "$validated" 'the validation of the profile'
prompt=$(grep -n -m1 'read -r -p' "$pre" | cut -d: -f1)
first_run=$(grep -n -m1 '^run ' "$pre" | cut -d: -f1)
(( validated < prompt && validated < first_run )) || fail '00-pre-chroot.sh validates the profile too late'
validated=$(grep -n -x -F "validate_profile || die \"The settings of host '\$HOST' are invalid.\"" "$post" | cut -d: -f1) || true
[[ $validated =~ ^[0-9]+$ ]] || fail '01-post-chroot.sh does not stop on an invalid profile'
top_level "$post" "$validated" 'the validation of the staged profile'

# The preflight stops on an invalid profile before it calls pacman or curl.
cp -R "$repo/common" "$work/common"
mkdir "$work/hosts" "$work/bin"
sed 's/^HOSTNAME=.*/HOSTNAME=""/' "$repo/hosts/nb.env" > "$work/hosts/bad.env"
for tool in pacman pacman-conf curl; do
  printf '#!/bin/sh\necho "%s was called" >&2\nexit 97\n' "$tool" > "$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done
status=0
output=$(PATH="$work/bin:$PATH" bash "$work/common/preflight.sh" bad 2>&1) || status=$?
[[ $status == 1 && $output == *"Invalid HOSTNAME ''"* && $output == *"settings of host 'bad' are invalid"* ]] ||
  fail "preflight with an invalid profile: status $status: $output"
[[ $output != *'was called'* ]] || fail 'the preflight went on with an invalid profile'
