#!/bin/bash
# nvme-erase.sh - the hardware erase of an NVMe namespace: Format NVM with
# cryptographic erase, Sanitize Crypto Erase, Sanitize Block Erase and a
# second format. Sourced by 00-pre-chroot.sh after lib.sh and defaults.env;
# not meant to be executed.

# SANITIZE_TIMEOUT is provided by defaults.env, sourced by the calling script.
# shellcheck disable=SC2154

# nvme-cli 3 groups Identify and Get Log subcommands into plugins.
if nvme id version >/dev/null 2>&1; then
  nvme_list_ns=(id ns-list)
  nvme_id_ctrl=(id ctrl)
  nvme_id_ns=(id ns)
  nvme_sanitize_log=(log sanitize)
else
  nvme_list_ns=(list-ns)
  nvme_id_ctrl=(id-ctrl)
  nvme_id_ns=(id-ns)
  nvme_sanitize_log=(sanitize-log)
fi

check_nvme_sanitize() {
  local device=$1 action=$2 expected_sanact
  local deadline=$(( SECONDS + SANITIZE_TIMEOUT ))
  local output prog_lo prog_hi stat_lo stat_hi cmd_lo cmd_hi sprog sstat status sanact
  case "$action" in
    start-crypto-erase) expected_sanact=4 ;;
    start-block-erase) expected_sanact=2 ;;
    *) die "Unknown sanitize action: $action" ;;
  esac
  while true; do
    # The first eight bytes are SPROG, SSTAT and the initiating command's CDW10.
    if ! output=$(nvme "${nvme_sanitize_log[@]}" "$device" --raw-binary | od -An -tx1); then
      die "Failed to read sanitize log for $device."
    fi
    read -r prog_lo prog_hi stat_lo stat_hi cmd_lo _ _ cmd_hi _ <<< "$output"
    if [[ -z "$cmd_hi" ]]; then
      die "Incomplete sanitize log for $device."
    fi
    sprog=$(( 16#$prog_hi$prog_lo ))
    sstat="0x$stat_hi$stat_lo"
    # An idle SPROG alone also occurs after failure. Check SSTAT and SANACT.
    status=$(( sstat & 0x7 ))
    sanact=$(( 16#$cmd_lo & 0x7 ))
    case "$status" in
      1)
        if (( sprog != 65535 || sanact != expected_sanact )); then
          die "Sanitize log does not confirm $action on $device (SPROG=$sprog, SSTAT=$sstat, SANACT=$sanact)."
        fi
        verbose "$action completed on $device."
        return 0 ;;
      2) ;;  # In progress.
      3) die "Sanitize FAILED on $device (SSTAT=$sstat)." ;;
      *) die "Unexpected sanitize status for $action on $device (SSTAT=$sstat)." ;;
    esac
    if (( SECONDS >= deadline )); then
      die "Sanitize on $device may still be running after ${SANITIZE_TIMEOUT}s. Check its sanitize log before retrying (SPROG=$sprog, SSTAT=$sstat)."
    fi
    verbose "Waiting for sanitize on $device... (SPROG=$sprog, SSTAT=$sstat)"
    sleep 5
  done
}

# Sanitize acts on the subsystem. Accept only a locally attached controller
# for which the selected disk is the sole allocated namespace. The tests
# pass a directory of their own in place of /sys as third argument.
read_erase_plan() {
  local disk=$1 name=${1##*/} sys=${3:-/sys} subsystem nsid ctrl caps oacs fna sanicap geometry matches=()
  local -n result=$2
  subsystem=$(cat "$sys/class/block/$name/device/subsysnqn")
  nsid=$(cat "$sys/class/block/$name/nsid")
  [[ -n "$subsystem" && "$nsid" =~ ^[1-9][0-9]*$ ]] || die "Cannot identify $disk."
  for ctrl in "$sys"/class/nvme/nvme*; do
    if [[ -r "$ctrl/subsysnqn" && "$(< "$ctrl/subsysnqn")" == "$subsystem" ]]; then
      matches+=("$ctrl")
    fi
  done
  [[ ${#matches[@]} == 1 ]] || die "Cannot isolate one controller for $disk."
  ctrl=${matches[0]}
  [[ "$(< "$ctrl/transport")" == pcie ]] || die "Refusing subsystem sanitize on a fabric."
  ctrl="/dev/${ctrl##*/}"
  nvme "${nvme_list_ns[@]}" "$ctrl" --all -o json |
    jq -e --argjson id "$nsid" '[.nsid_list[].nsid] == [$id]' >/dev/null ||
    die "Cannot verify a single allocated namespace for $disk. Secure erase can be skipped."
  caps=$(nvme "${nvme_id_ctrl[@]}" "$ctrl" -o json |
    jq -er '[.oacs, .fna, .sanicap] | select(all(.[]; type == "number" and . == floor and . >= 0 and . <= 4294967295)) | @tsv') ||
    die "Cannot read erase capabilities for $disk."
  read -r oacs fna sanicap <<< "$caps"
  (( (oacs & 2) && (fna & 4) )) || die "$disk does not support Format NVM with cryptographic erase."
  (( (sanicap & 3) == 3 )) || die "$disk must support both Sanitize Crypto Erase and Sanitize Block Erase."

  geometry=$(nvme "${nvme_id_ns[@]}" "$disk" -o json |
    jq -er '[.flbas, .dps] | select(all(.[]; type == "number" and . == floor and . >= 0 and . <= 255)) | @tsv') ||
    die "Cannot read the current namespace format for $disk."
  # shellcheck disable=SC2034 # result is a nameref to the caller's variable.
  printf -v result '%s\t%s' "$ctrl" "$geometry"
}

format_nvme() {
  # ERASE already confirmed the selected disk. nvme format --force also drops
  # O_EXCL, so retain our own exclusive namespace claim until nvme exits.
  python3 -I - "$@" <<'PY'
import os
import sys

disk = sys.argv[1]
try:
    claim = os.open(disk, os.O_RDONLY | os.O_EXCL)
except OSError as error:
    sys.exit(f"Cannot exclusively open {disk}: {error.strerror}")
os.set_inheritable(claim, True)
os.execvp("nvme", ["nvme", "format", disk, "--force", *sys.argv[2:]])
PY
}

erase_nvme() {
  local disk=$1 disk_seq=$2 plan=$3 ctrl flbas dps action current_plan
  read -r ctrl flbas dps <<< "$plan"
  # FLBAS encodes the LBA format index in bits 6:5 and 3:0. Preserve the
  # metadata placement and protection information through both formats too.
  local format_args=(--ses=2 "--lbaf=$(( (flbas & 15) | ((flbas & 96) >> 1) ))"
    "--ms=$(( (flbas >> 4) & 1 ))" "--pi=$(( dps & 7 ))" "--pil=$(( (dps >> 3) & 1 ))")
  for action in format start-crypto-erase start-block-erase format; do
    check_confirmed_disk "$disk" "$disk_seq"
    read_erase_plan "$disk" current_plan
    [[ "$current_plan" == "$plan" ]] || die "The confirmed erase plan changed for $disk."
    if [[ "$action" == format ]]; then
      run format_nvme "$disk" "${format_args[@]}"
      run udevadm settle
    else
      run nvme sanitize "$ctrl" -a "$action"
      check_nvme_sanitize "$ctrl" "$action"
    fi
  done
}
