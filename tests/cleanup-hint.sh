#!/bin/bash
set -euo pipefail
# A stopped installation prints recovery advice for its stage.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/lib.sh
source "$common/lib.sh"
# shellcheck source=../common/defaults.env
source "$common/defaults.env"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}
# shellcheck source=lib/blocks.sh
source "$(dirname "$0")/lib/blocks.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# Swap and mounts go first, then what lies below them. The games mapping
# exists on the desktop only.
expected=$'swapoff /dev/vg/swap\numount -R /mnt\nvgchange -an vg\ncryptsetup close cryptlvm'
for host in nb nb-nee; do
  [[ $(cleanup_commands "$host") == "$expected" ]] || fail "unexpected commands for $host: $(cleanup_commands "$host")"
done
expected=$'swapoff /dev/vg/swap\numount -R /mnt\ncryptsetup close cryptgames\nvgchange -an vg\ncryptsetup close cryptlvm'
[[ $(cleanup_commands pc) == "$expected" ]] || fail "unexpected commands for pc: $(cleanup_commands pc)"

# The hint of 00-pre-chroot.sh, taken from the script: silent after a
# successful run, with the commands after an error.
hint=$(sed -n '/^cleanup_hint() {$/,/^}$/p' "$common/00-pre-chroot.sh")
[[ -n $hint ]] || fail '00-pre-chroot.sh has no cleanup_hint'
eval "$hint"
HOST=pc
output=$(true; cleanup_hint)
[[ -z $output ]] || fail "a hint after success: $output"
output=$( (exit 1) || cleanup_hint)
default_hint="The installation stopped. The way on is a new run from the start. Release the target first (a command for something that is not open fails harmlessly):"
[[ $output == "$(error_message "$default_hint")"$'\n'"$(cleanup_commands pc | sed 's/^/  /')" ]] ||
  fail "unexpected default hint: $output"

STAGE_DIR=$work
for stage in secure-boot old-entries; do
  echo "$stage" > "$STAGE_DIR/stage"
  output=$( (exit 1) || cleanup_hint)
  case "$stage" in
    secure-boot)
      expected="The new loader is registered and old boot entries are still present. Secure Boot setup failed. Keep the target mounted and keep the generated keys. Inspect the enrollment before powering off. See README: Secure Boot, 'If enrollment or readback fails'."
      ;;
    old-entries)
      expected="The new loader is registered, but removing old boot entries failed. Keep the target mounted and inspect efibootmgr -v. See README: What the scripts do, 'If removal fails'."
      ;;
  esac
  [[ $output == "$(error_message "$expected")" ]] || fail "unexpected $stage hint: $output"
  [[ $output != *'new run'* && $output != *swapoff* && $output != *umount* &&
     $output != *vgchange* && $output != *'cryptsetup close'* ]] || fail "$stage hint advises releasing or restarting"
  output=$(true; cleanup_hint)
  [[ -z $output ]] || fail "a $stage hint after success: $output"
done

# Completion wins over a stale stage file and still works after staging cleanup.
# shellcheck disable=SC2034 # Read by the extracted cleanup_hint.
chroot_complete=1
dbx_hint="The installation is complete except for the firmware's revocation list (dbx), see the message above. Finish by hand: unmount with umount -R /mnt if /mnt is still mounted, then poweroff"
completed_hint="The installation is complete. Only unmounting or power-off failed. Finish by hand: unmount with umount -R /mnt if /mnt is still mounted, then poweroff"
for staging in present removed; do
  [[ $staging != removed ]] || rm "$STAGE_DIR/stage"
  for dbx_pending in 0 1; do
    output=$( (exit 1) || cleanup_hint)
    expected=$completed_hint
    [[ $dbx_pending != 1 ]] || expected=$dbx_hint
    [[ $output == "$(error_message "$expected")" ]] || fail "unexpected completed hint: $output"
  done
done
unset chroot_complete dbx_pending
# Registration, empty, unreadable and unknown stages use the default advice.
# Exercise an EXIT trap with errexit enabled, as in the actual installer.
for stage in boot-entry empty unreadable unknown; do
  printf '%s\n' "$stage" > "$STAGE_DIR/stage"
  [[ $stage != empty ]] || : > "$STAGE_DIR/stage"
  set +e
  output=$(
    set -e
    if [[ $stage == unreadable ]]; then
      # A stub makes the read fail even when the test runs as root.
      # shellcheck disable=SC2329
      cat() { echo 'Permission denied' >&2; return 1; }
    fi
    trap cleanup_hint EXIT
    exit 1
  )
  status=$?
  set -e
  [[ $status == 1 ]] || fail "$stage trap changed the exit status"
  [[ $output == "$(error_message "$default_hint")"$'\n'"$(cleanup_commands pc | sed 's/^/  /')" ]] || fail "$stage stage lost the default hint"
done

# Exercise the actual handover with stubs, including a failed final unmount.
handover=$(sed -n '/^if arch-chroot -S \/mnt \/root\/install\/01-post-chroot.sh; then$/,$p' "$common/00-pre-chroot.sh")
[[ -n $handover ]] || fail 'chroot handover not found'
# shellcheck disable=SC2329
arch-chroot() { return "$chroot_status"; }
# shellcheck disable=SC2329
unmount_target() { [[ $finish_failure != umount ]]; }
# shellcheck disable=SC2329
update_dbx() {
  [[ $1 == /sys/firmware/efi/efivars && $dbx_pending == 1 ]] || fail 'unexpected dbx call or pending flag'
  echo dbx-called
  [[ $finish_failure != dbx ]] || die 'injected dbx failure'
}
# shellcheck disable=SC2329
run() {
  case "$1" in
    rm) rm -rf -- "$STAGE_DIR" ;;
    poweroff) [[ $1 != "$finish_failure" ]] || exit 1 ;;
    *) fail "unexpected command: $*" ;;
  esac
}
for stage in early boot-entry secure-boot old-entries complete-unmount complete-poweroff complete-dbx complete-no-secure-boot; do
  mkdir -p "$STAGE_DIR"
  if [[ $stage == early ]]; then rm "$STAGE_DIR/stage"; else echo "$stage" > "$STAGE_DIR/stage"; fi
  chroot_status=1 finish_failure=umount SECURE_BOOT=0
  if [[ $stage == complete-* ]]; then chroot_status=0 SECURE_BOOT=1; fi
  if [[ $stage == complete-poweroff ]]; then finish_failure=poweroff; fi
  if [[ $stage == complete-dbx ]]; then finish_failure=dbx; fi
  if [[ $stage == complete-no-secure-boot ]]; then SECURE_BOOT=0; fi
  set +e
  output=$(set -e; trap cleanup_hint EXIT; eval "$handover" <<< y)
  status=$?
  set -e
  (( status != 0 )) || fail "$stage handover unexpectedly succeeded"
  if [[ $stage == complete-* ]]; then
    expected=$completed_hint
    if [[ $stage == complete-dbx ]]; then
      expected=$dbx_hint
      [[ $output == *'injected dbx failure'* && $output != *'Installation complete.'* ]] || fail 'dbx failure did not stop completion'
    fi
    [[ $output == *"$expected"* && $output != *'new run'* && $output != *'failed inside the chroot'* ]] || fail 'completed handover lost its hint'
    if [[ $SECURE_BOOT == 1 ]]; then
      [[ $output == *dbx-called* ]] || fail 'completed chroot did not update dbx'
    else
      [[ $output != *dbx-called* ]] || fail 'dbx update ran without Secure Boot'
    fi
  else
    [[ $output != *dbx-called* ]] || fail 'dbx update ran after a failed chroot'
    [[ $output == *'01-post-chroot.sh failed inside the chroot.'* ]] || fail 'missing chroot failure message'
    if [[ $stage == early ]]; then
      [[ $output == *'cannot be run a second time'* ]] || fail 'missing early restart restriction'
    elif [[ $stage == boot-entry ]]; then
      [[ $output == *"$default_hint"* && $output == *'cryptsetup close'* ]] || fail 'registration failure lost the default hint'
    else
      [[ $output != *'cannot be run a second time'* && $output != *'new run'* ]] || fail "$stage handover advises restarting"
    fi
  fi
done

# The trap is set after the confirmation and before anything is erased.
line() { grep -n -m1 -- "$1" "$common/00-pre-chroot.sh" | cut -d: -f1; }
confirmed=$(line 'Type ERASE to confirm this plan')
trap_set=$(line '^trap cleanup_hint EXIT$') || fail 'the hint is not set as EXIT trap'
top_level "$common/00-pre-chroot.sh" "$trap_set" 'the EXIT trap'
erase=$(line '^    erase_nvme ')
(( confirmed < trap_set && trap_set < erase )) || fail 'the trap is not set between the confirmation and the erase'
