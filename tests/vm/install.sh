#!/bin/bash
# install.sh HOST ISO WORKDIR - install a host profile in a QEMU guest and
# start the result from its disk, to try the whole installer without a real
# machine. The guest's disks are image files that this script creates in
# WORKDIR. It never passes a device of this machine to the guest.
#
# The guest starts the Arch ISO with UEFI firmware in Secure Boot setup mode,
# gets the committed state (HEAD) of this repository and runs
# 00-pre-chroot.sh. answers.exp types the answers. Then the guest starts from
# the image, and this script checks the installed system over SSH: LUKS,
# the user UID, resume device, keyboard layout, firewall and boot files.
# It prints disk usage and firmware status, then boots the LTS kernel too.
# Secure Boot is checked on both boots when the profile enables it, and the
# revocation list (dbx) must be filled.
#
# Settings from the environment, with their defaults:
#   DISK_SIZE=60G GAMES_SIZE=4G   sizes of the image files (games: pc only)
#   ROOT_SIZE=30G SWAP_SIZE=2G    replace the sizes of the profile in the guest
#   CPUS=4 MEM=6144 SSH_PORT=2222
#   PASSWORD=testpass1234         LUKS, root and user password of the guest
#   OVMF_CODE, OVMF_VARS          firmware with Secure Boot and its empty variables
set -euo pipefail

die() {
  printf 'install.sh: %s\n' "$1" >&2
  exit 1
}

[[ $# == 3 ]] || die 'usage: install.sh HOST ISO WORKDIR'
host=$1 iso=$2 work=$3
repo=$(cd "$(dirname "$0")/../.." && pwd)
DISK_SIZE=${DISK_SIZE:-60G} GAMES_SIZE=${GAMES_SIZE:-4G}
ROOT_SIZE=${ROOT_SIZE:-30G} SWAP_SIZE=${SWAP_SIZE:-2G}
CPUS=${CPUS:-4} MEM=${MEM:-6144} SSH_PORT=${SSH_PORT:-2222}
PASSWORD=${PASSWORD:-testpass1234}
OVMF_CODE=${OVMF_CODE:-/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/edk2/x64/OVMF_VARS.4m.fd}

[[ -f $repo/hosts/$host.env ]] || die "unknown host '$host'"
[[ -d $work ]] || die "WORKDIR '$work' is not a directory"
# Physical keys are read with a German console layout, which swaps y and z.
[[ $PASSWORD =~ ^[a-x0-9]+$ ]] || die 'PASSWORD may only have lowercase letters except y and z (German console layout), and digits'
for tool in qemu-system-x86_64 qemu-img expect ssh ssh-keygen sshpass python3 mkfs.vfat mcopy git; do
  command -v "$tool" > /dev/null || die "missing tool: $tool"
done
[[ -r /dev/kvm && -w /dev/kvm ]] || die 'no access to /dev/kvm'
work=$(cd "$work" && pwd)
# shellcheck disable=SC2016 # The inner shell expands its own arguments.
# One value per line: USER_UID may be empty.
mapfile -t profile < <(bash -c 'source "$1/common/defaults.env" && source "$1/hosts/$2.env" && printf "%s\n" "$USERNAME" "$SECURE_BOOT" "$USER_UID" "$VG_NAME"' _ "$repo" "$host")
user=${profile[0]} SECURE_BOOT=${profile[1]} USER_UID=${profile[2]} VG_NAME=${profile[3]}

# Everything that QEMU opens must be a regular file. This refuses a block
# device, and a link to one, whatever the arguments are.
regular_file() {
  [[ -f $1 ]] || die "$1 is not a regular file"
}

disks=("$work/$host-system.qcow2")
[[ $host != pc ]] || disks+=("$work/$host-games.qcow2")
vars="$work/$host-vars.fd" seed="$work/$host-seed.img" key="$work/$host-ssh-key"
log="$work/$host-install.log" pidfile="$work/$host-qemu.pid" qmp="$work/$host-qmp.sock"
for file in "${disks[@]}" "$vars" "$seed"; do
  [[ ! -e $file && ! -L $file ]] || regular_file "$file"
  rm -f -- "$file"
done
regular_file "$iso"
regular_file "$OVMF_CODE"
regular_file "$OVMF_VARS"

qemu-img create -q -f qcow2 "${disks[0]}" "$DISK_SIZE"
[[ $host != pc ]] || qemu-img create -q -f qcow2 "${disks[1]}" "$GAMES_SIZE"
cp -- "$OVMF_VARS" "$vars"
# The ISO runs cloud-init, which takes the SSH key for root from this volume.
rm -f -- "$key" "$key.pub"
ssh-keygen -q -t ed25519 -N '' -C vm-install -f "$key"
seed_dir=$(mktemp -d)
trap 'rm -rf -- "$seed_dir"' EXIT
printf 'instance-id: vm-install\n' > "$seed_dir/meta-data"
printf '#cloud-config\ndisable_root: false\nssh_authorized_keys:\n  - %s\n' "$(< "$key.pub")" > "$seed_dir/user-data"
truncate -s 2M "$seed"
mkfs.vfat -n CIDATA "$seed" > /dev/null
mcopy -i "$seed" "$seed_dir/meta-data" "$seed_dir/user-data" ::

# start_guest [iso]: start the guest in the background, with or without the ISO.
start_guest() {
  local file i=0 args=(
    -name "vm-install-$host" -machine 'q35,smm=on,accel=kvm' -cpu host -smp "$CPUS" -m "$MEM"
    -global 'driver=cfi.pflash01,property=secure,value=on'
    -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE"
    -drive "if=pflash,format=raw,unit=1,file=$vars"
    -display none -qmp "unix:$qmp,server,nowait" -pidfile "$pidfile" -daemonize)
  for file in "${disks[@]}" "$vars"; do
    regular_file "$file"
  done
  for file in "${disks[@]}"; do
    args+=(-drive "file=$file,if=none,id=disk$i,format=qcow2" -device "nvme,serial=vminstall$i,drive=disk$i")
    i=$((i + 1))
  done
  if [[ $# == 1 ]]; then
    args+=(-drive "file=$iso,if=none,id=cd,media=cdrom,readonly=on" -device 'ide-cd,drive=cd,bootindex=1'
      -drive "file=$seed,if=none,id=seed,format=raw,readonly=on" -device qemu-xhci -device 'usb-storage,drive=seed')
  fi
  args+=(-netdev "user,id=net,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22")
  if [[ $host == pc ]]; then
    # The pc profile expects its network card as enp5s0: bus 5 is the fifth root port.
    for i in 1 2 3 4 5; do
      args+=(-device "pcie-root-port,id=port$i,chassis=$i,slot=$i")
    done
    args+=(-device 'e1000e,netdev=net,bus=port5')
  else
    args+=(-device 'virtio-net-pci,netdev=net')
  fi
  qemu-system-x86_64 "${args[@]}"
}

guest_runs() {
  [[ -s $pidfile ]] && kill -0 "$(< "$pidfile")" 2> /dev/null
}

ssh_options=(-p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
  -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=30)
live() {
  ssh -i "$key" "${ssh_options[@]}" root@127.0.0.1 "$@"
}
# Run a command as root on the installed system.
installed() {
  printf '%s\n' "$PASSWORD" | SSHPASS=$PASSWORD sshpass -e ssh "${ssh_options[@]}" -o PreferredAuthentications=password \
    "$user@127.0.0.1" "sudo -S -p '' bash -c $(printf '%q' "$1")"
}

# --- installation from the ISO -----------------------------------------------
start_guest iso
echo "Guest started from the ISO. Waiting for its SSH server."
for _ in $(seq 120); do
  live true 2> /dev/null && break
  guest_runs || die 'the guest stopped'
  sleep 5
done
live true || die 'no SSH connection to the live system'
# The ISO fills pacman's keyring after its start. Until then pacman trusts no
# package signature and the installer stops at its first download.
live 'until systemctl is-active --quiet pacman-init.service; do sleep 2; done'
git -C "$repo" archive --prefix=install/ HEAD | live 'rm -rf /root/install && tar -x -C /root'
# shellcheck disable=SC2029 # The sizes are meant to expand here.
live "sed -i -e 's/^SWAP_SIZE=.*/SWAP_SIZE=\"$SWAP_SIZE\"/' -e 's/^ROOT_SIZE=.*/ROOT_SIZE=\"$ROOT_SIZE\"/' /root/install/hosts/$host.env"
echo "Installing '$host'. The output goes to $log."
PASSWORD=$PASSWORD expect "$repo/tests/vm/answers.exp" "$log" \
  ssh -tt -i "$key" "${ssh_options[@]}" root@127.0.0.1 "cd /root/install && bash common/00-pre-chroot.sh $host" > /dev/null ||
  die "the installation failed, see $log"
unmounted=0
for attempt in {1..24}; do
  echo "Unmounting /mnt (attempt $attempt/24)."
  if live '! mountpoint -q /mnt || umount -R /mnt'; then
    unmounted=1
    break
  else
    status=$?
    if (( status == 255 )); then
      echo "SSH connection failed (attempt $attempt/24)."
    else
      echo "Unmount failed with status $status (attempt $attempt/24)."
    fi
  fi
  if (( attempt < 24 )); then
    sleep 5
  fi
done
if (( ! unmounted )); then
  # shellcheck disable=SC2016 # The target variable expands in the guest.
  live 'findmnt -R -n -o TARGET,SOURCE /mnt
if command -v fuser > /dev/null 2>&1; then
  findmnt -R -r -n -o TARGET /mnt | while IFS= read -r target; do
    fuser -vm "$target"
  done
fi
systemctl list-units --no-pager "arch-chroot*"' || true
  die 'the target /mnt could not be unmounted'
fi
live poweroff || true
for _ in $(seq 60); do
  guest_runs || break
  sleep 2
done
! guest_runs || die 'the guest did not power off'

# Unlock the installed system after either boot. NAME identifies failures.
unlock_guest() {
  local name=$1
  echo "Typing the passphrase for $name until SSH answers."
  for _ in $(seq 40); do
    guest_runs || die "the guest stopped during $name"
    PASSWORD=$PASSWORD python3 -I - "$qmp" << 'PY' || true
import json, os, socket, sys, time
connection = socket.socket(socket.AF_UNIX)
connection.connect(sys.argv[1])
stream = connection.makefile("rw")
def command(name, **arguments):
    stream.write(json.dumps({"execute": name, "arguments": arguments}) + "\n")
    stream.flush()
    while "return" not in json.loads(stream.readline()):
        pass
stream.readline()
command("qmp_capabilities")
for key in [*os.environ["PASSWORD"], "ret"]:
    command("send-key", keys=[{"type": "qcode", "data": key}])
    time.sleep(0.1)
PY
    sleep 10
    ! installed true 2> /dev/null || break
  done
  installed true || die "no SSH connection after $name"
}

# --- first start from the disk -----------------------------------------------
start_guest
unlock_guest 'the first disk boot'

# check NAME COMMAND: the command runs in the guest.
result=0
check() {
  if installed "$2" > /dev/null 2>&1; then
    echo "ok      $1"
  else
    echo "FAILED  $1"
    result=1
  fi
}
# shellcheck disable=SC2016 # The guest expands this.
check 'the system reaches the state running' '[[ $(systemctl is-system-running --wait) == running ]]'
check 'no bare kernel on the ESP' '! compgen -G "/boot/vmlinuz-*"'
if [[ $host == pc ]]; then
  # The mount is nofail, so the boot does not wait for it: give it a minute.
  # shellcheck disable=SC2016 # The guest expands this.
  check 'the games disk is mounted' 'for _ in $(seq 30); do findmnt /data/games && exit; sleep 2; done; exit 1'
  if ! installed 'findmnt /data/games' > /dev/null 2>&1; then
    installed 'journalctl -b --no-pager | grep -i "cryptgames\|data-games"; systemctl status --no-pager data-games.mount' || true
  fi
fi
if [[ $SECURE_BOOT == 1 ]]; then
  # shellcheck disable=SC2016 # The guest expands this.
  check 'Secure Boot is enabled' 'grep -q "Secure Boot: enabled" <<< "$(bootctl status 2> /dev/null)"'
  # shellcheck disable=SC2016 # The guest expands this.
  check 'sbctl verify finds every file signed' 'out=$(sbctl verify 2>&1) && [[ $out == *"is signed"* && $out != *"not signed"* ]]'
  # shellcheck disable=SC2016 # The guest expands this.
  check 'the revocation list (dbx) is filled' 'for dbx in /sys/firmware/efi/efivars/dbx-*; do [[ -e $dbx ]] && size=$(stat -c %s "$dbx") && (( size > 4 )) || exit 1; done'
fi
# shellcheck disable=SC2016 # The guest expands this.
check 'the root file system is on LUKS' 'grep -qx crypt <<< "$(lsblk -nrso TYPE "$(findmnt -nro SOURCE /)")"'
[[ -z $USER_UID ]] || check 'the user has the UID of the profile' "[[ \$(id -u $(printf '%q' "$user")) == $(printf '%q' "$USER_UID") ]]"
# shellcheck disable=SC2016 # The guest expands this after the volume group assignment.
check 'the kernel command line names the swap volume as resume device' "VG_NAME=$(printf '%q' "$VG_NAME"); "'uuid=$(blkid -s UUID -o value "/dev/$VG_NAME/swap") && [[ -n $uuid && " $(< /proc/cmdline) " == *" resume=UUID=$uuid "* && -n $(swapon --noheadings --show=NAME) ]]'
# shellcheck disable=SC2016 # The guest expands this.
check 'the X11 keyboard layout is at' 'grep -Eq "^[[:space:]]*X11 Layout: at[[:space:]]*$" <<< "$(localectl status)"'
# shellcheck disable=SC2016 # The guest expands this.
check 'firewalld runs with the default zone public' '[[ $(firewall-cmd --state) == running && $(firewall-cmd --get-default-zone) == public ]]'
# shellcheck disable=SC2016 # The guest expands this.
[[ $host != pc ]] || check 'the LAN bridge is in the home zone' '[[ $(firewall-cmd --get-zone-of-interface=bridge0) == home ]]'

# These reports are for information only.
for command in 'df -B1 --output=used,avail /home' 'sbctl status'; do
  echo "--- $command"
  installed "$command" || true
done

# --- start the LTS kernel ----------------------------------------------------
lts_entry=$(installed "bootctl list --json=short | jq -r '[.[].id | select(contains(\"lts\"))][0] // empty'") || lts_entry=
check 'an LTS boot entry exists' "[[ -n $(printf '%q' "$lts_entry") ]]"
if [[ -n $lts_entry ]]; then
  installed "bootctl set-oneshot $(printf '%q' "$lts_entry")" || die 'could not select the LTS boot entry'
  installed 'systemctl reboot' 2> /dev/null || true
  for _ in $(seq 60); do
    installed true 2> /dev/null || break
    sleep 2
  done
  ! installed true 2> /dev/null || die 'the SSH connection did not close for the LTS reboot'
  unlock_guest 'the LTS boot'
  # shellcheck disable=SC2016 # The guest expands this.
  check 'the LTS kernel runs' '[[ $(uname -r) == *-lts ]]'
  if [[ $SECURE_BOOT == 1 ]]; then
    # shellcheck disable=SC2016 # The guest expands this.
    check 'Secure Boot is enabled with the LTS kernel' 'grep -q "Secure Boot: enabled" <<< "$(bootctl status 2> /dev/null)"'
  fi
fi
installed 'systemctl poweroff' 2> /dev/null || true
exit "$result"
