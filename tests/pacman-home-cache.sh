#!/bin/bash
set -euo pipefail
# Run pacman-home-cache with stubs for ip, nmcli, setpriv and the NAS check.

common="$(cd "$(dirname "$0")/../common" && pwd)"
# shellcheck source=../common/defaults.env
source "$common/defaults.env"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export FAKE="$work/fake"
mkdir -p "$work/bin"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  if [[ -s $work/out ]]; then sed 's/^/  helper: /' "$work/out" >&2; fi
  exit 1
}

# The copy uses test paths and calls the fake verifier without python or root.
helper="$work/pacman-home-cache"
# shellcheck disable=SC2016 # the expressions match shell code literally
sed -e "s|^config=/etc/pacman.d/home-network-cache\$|config=$work/config|" \
  -e "s|^state=/run/pacman-home-cache\$|state=$work/state|" \
  -e "s|^probe=/usr/local/libexec/pacman-verify-nas-key\$|probe=$work/bin/probe|" \
  -e 's|/usr/bin/python3 -I "\$probe"|"$probe"|' \
  -e '/^\[\[ \$EUID == 0 \]\]/d' \
  "$common/pacman-home-cache" > "$helper"
chmod 755 "$helper"
if grep -n -E '/etc/pacman\.d|/run/pacman|pacman-verify-nas-key|python3|EUID' "$helper" >&2; then
  fail 'the helper copy still uses a system path'
fi

# ip -4 -o route get ADDRESS ipproto tcp dport PORT uid UID
cat > "$work/bin/ip" <<'EOF'
#!/bin/bash
[[ "$1 $2 $3 $4" == '-4 -o route get' ]] || exit 1
address=$5 uid=${11}
route=$(awk -v address="$address" -v uid="$uid" '
  $1 == address && ($2 == uid || $2 == "*") { $1 = $2 = ""; sub(/^ +/, ""); print; exit }
' "$FAKE/routes")
[[ -n $route ]] || exit 2
printf '%s %s uid %s \\    cache \n' "$address" "$route" "$uid"
EOF

# nmcli -g FIELDS device show DEVICE, nmcli -g FIELDS connection show uuid UUID
cat > "$work/bin/nmcli" <<'EOF'
#!/bin/bash
case "$3 $4" in
  'device show') file=$FAKE/device/$5 ;;
  'connection show') file=$FAKE/connection/$6 ;;
  *) exit 1 ;;
esac
[[ -f $file ]] || exit 10
cat -- "$file"
EOF

# The helper drops privileges with setpriv options before the command.
cat > "$work/bin/setpriv" <<'EOF'
#!/bin/bash
while [[ $1 == --* ]]; do shift; done
exec "$@"
EOF

# No DownloadUser: pacman downloads as root.
cat > "$work/bin/pacman-conf" <<'EOF'
#!/bin/bash
[[ $1 == DownloadUser ]]
EOF

cat > "$work/bin/systemctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE/systemctl.log"
EOF

# Stands in for pacman-verify-nas-key. The test sets the status per address:
# 0 verified, 1 unreachable, 2 a different host key.
cat > "$work/bin/probe" <<'EOF'
#!/bin/bash
IFS= read -r fingerprint
printf '%s %s %s\n' "$1" "$2" "$fingerprint" >> "$FAKE/probe.log"
status=1
if [[ -f $FAKE/probe-status/$1 ]]; then status=$(<"$FAKE/probe-status/$1"); fi
exit "$status"
EOF
chmod 755 "$work/bin/"*

fingerprint=SHA256:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ
# The lines that setup-home-cache.sh writes. Their addresses are in the routes.
lan_line="CacheServer = $CACHE_SERVER"
transfer_line="CacheServer = $PC_CACHE_SERVER"
wifi_uuid=11111111-2222-3333-4444-555555555555
vpn_uuid=99999999-8888-7777-6666-555555555555
bridge_uuid=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
transfer_uuid=12345678-90ab-cdef-1234-567890abcdef

# reset PROFILE [enrolled] writes the files of setup-home-cache.sh, with the
# static cache list or after a successful enrollment.
reset() {
  local profile=$1 enrolled=${2:-}
  rm -rf -- "$work/config" "$work/state" "$FAKE"
  mkdir -p "$work/config/default" "$FAKE/device" "$FAKE/connection" "$FAKE/probe-status"
  : > "$FAKE/routes"
  printf '%s\n' "$lan_line" > "$work/config/server"
  : > "$work/config/checked.conf"
  if [[ $profile == pc ]]; then
    printf '%s\n' "$transfer_line" > "$work/config/transfer-server"
  fi
  if [[ -n $enrolled ]]; then
    ln -s ../checked.conf "$work/config/default/cache.conf"
    printf '%s\n' "$fingerprint" > "$work/config/nas-fingerprint"
  elif [[ $profile == pc ]]; then
    printf '%s\n' "$transfer_line" "$lan_line" > "$work/config/default/cache.conf"
  else
    printf '%s\n' "$lan_line" > "$work/config/default/cache.conf"
  fi
}

# add_route ADDRESS UID ROUTE... sets what ip route get prints, for any UID with *.
add_route() { printf '%s\n' "$*" >> "$FAKE/routes"; }
# add_device NAME TYPE UUID adds a connected NetworkManager device.
add_device() { printf '%s\n100 (connected)\n%s\n' "$2" "$3" > "$FAKE/device/$1"; }
# add_connection UUID FIELD... sets the profile fields the helper queries.
add_connection() {
  local uuid=$1
  shift
  printf '%s\n' "$@" > "$FAKE/connection/$uuid"
}
probe_status() { printf '%s\n' "$2" > "$FAKE/probe-status/$1"; }

home_wifi() {
  add_device wlan0 wifi "$wifi_uuid"
  add_connection "$wifi_uuid" infrastructure wpa-psk
  add_route 192.168.112.103 '*' dev wlan0 src 192.168.112.50
  add_route 192.168.112.2 '*' dev wlan0 src 192.168.112.50
}

pc_network() {
  add_device bridge0 bridge "$bridge_uuid"
  add_device transfer vlan "$transfer_uuid"
  add_connection "$transfer_uuid" 160 bridge0
  add_route 192.168.112.103 '*' dev bridge0 src 192.168.112.10
  add_route 192.168.112.2 '*' dev bridge0 src 192.168.112.10
  add_route 192.168.160.103 '*' dev transfer src 192.168.160.10
}

# run_helper ARG... records the exit status and the output of the helper.
run_helper() {
  status=0
  PATH="$work/bin:$PATH" "$helper" "$@" > "$work/out" 2>&1 || status=$?
}

expect_status() {
  [[ $status == "$2" ]] || fail "$1: exit status $status, expected $2"
}

expect_output() {
  grep -Fq -- "$2" "$work/out" || fail "$1: missing output '$2'"
}

# expect_cache NAME LINE... compares the volatile include with LINE...
expect_cache() {
  local name=$1
  shift
  if (( $# )); then printf '%s\n' "$@" > "$work/expected"; else : > "$work/expected"; fi
  if ! cmp -s "$work/expected" "$work/state/cache.conf"; then
    diff -u "$work/expected" "$work/state/cache.conf" >&2 || true
    fail "$name: unexpected cache include"
  fi
}

expect_no_probe() {
  [[ ! -e $FAKE/probe.log ]] || fail "$1: the NAS was probed"
}

# An unregistered host keeps its static list and ignores network events.
reset nb
home_wifi
probe_status 192.168.112.2 0
run_helper wlan0 up
expect_status 'static event' 0
expect_cache 'static event'
expect_no_probe 'static event'
run_helper
expect_status 'static run' 0
expect_output 'static run' 'Static home caches are active.'
[[ ! -L $work/config/default/cache.conf && $(<"$work/config/default/cache.conf") == "$lan_line" ]] ||
  fail 'static run: the static list changed'

# Notebook enrollment over WPA Wi-Fi.
reset nb
home_wifi
probe_status 192.168.112.2 0
run_helper --trust-nas <<< "$fingerprint"
expect_status 'notebook enrollment' 0
expect_output 'notebook enrollment' 'NAS identity verified.'
expect_cache 'notebook enrollment' "$lan_line"
[[ $(readlink "$work/config/default/cache.conf") == ../checked.conf ]] ||
  fail 'notebook enrollment: no checked-mode link'
[[ $(<"$work/config/nas-fingerprint") == "$fingerprint" ]] ||
  fail 'notebook enrollment: wrong saved fingerprint'
[[ $(stat -c %a "$work/config/nas-fingerprint") == 600 ]] ||
  fail 'notebook enrollment: the fingerprint file is not private'
grep -Fxq "192.168.112.2 2222 $fingerprint" "$FAKE/probe.log" ||
  fail 'notebook enrollment: the verifier did not get the fingerprint'
[[ ! -e $FAKE/systemctl.log ]] || fail 'notebook enrollment: started the PC route monitor'

# A different host key leaves the static list in place.
reset nb
home_wifi
probe_status 192.168.112.2 2
run_helper --trust-nas <<< "$fingerprint"
expect_status 'mismatch' 1
expect_output 'mismatch' 'SSH host key mismatch at 192.168.112.2.'
expect_output 'mismatch' 'The configured static caches are still active.'
expect_cache 'mismatch'
[[ ! -L $work/config/default/cache.conf && ! -e $work/config/nas-fingerprint ]] ||
  fail 'mismatch: enrollment was saved'

# Events of an enrolled notebook enable the cache only after the check.
reset nb enrolled
home_wifi
probe_status 192.168.112.2 0
run_helper wlan0 up
expect_status 'enrolled event' 0
expect_cache 'enrolled event' "$lan_line"
[[ ! -s $work/out ]] || fail 'enrolled event: dispatcher run printed output'
run_helper wlan0 hostname
expect_cache 'unrelated event' "$lan_line"
rm -f -- "$FAKE/probe.log"
run_helper wlan0 pre-down
expect_status 'pre-down' 0
expect_cache 'pre-down'
expect_no_probe 'pre-down'

# Routes through a VPN do not qualify, even if the NAS would answer.
reset nb enrolled
add_device tun0 tun "$vpn_uuid"
add_route 192.168.112.103 '*' dev tun0 src 10.8.0.2
add_route 192.168.112.2 '*' dev tun0 src 10.8.0.2
probe_status 192.168.112.2 0
run_helper tun0 vpn-up
expect_status 'vpn event' 0
expect_cache 'vpn event'
expect_no_probe 'vpn event'
run_helper
expect_status 'vpn run' 1
expect_output 'vpn run' 'Pacoloco disabled: no cache route with a verified NAS.'

# Neither does an open Wi-Fi network.
reset nb enrolled
home_wifi
add_connection "$wifi_uuid" infrastructure ''
probe_status 192.168.112.2 0
run_helper wlan0 up
expect_cache 'open Wi-Fi'
expect_no_probe 'open Wi-Fi'

# PC enrollment checks the NAS on the transfer VLAN and on bridge0.
reset pc
pc_network
probe_status 192.168.160.103 0
probe_status 192.168.112.2 0
run_helper --trust-nas <<< "$fingerprint"
expect_status 'pc enrollment' 0
expect_cache 'pc enrollment' "$transfer_line" "$lan_line"
grep -Fxq -- '--no-block start pacman-home-cache-monitor.service' "$FAKE/systemctl.log" ||
  fail 'pc enrollment: the route monitor was not started'

# A different host key on the transfer VLAN excludes only that path.
reset pc enrolled
pc_network
probe_status 192.168.160.103 2
probe_status 192.168.112.2 0
run_helper transfer up
expect_status 'transfer mismatch' 0
expect_cache 'transfer mismatch' "$lan_line"

# Without SSH on the VLAN, the NAS verified on its parent bridge confirms it.
reset pc enrolled
pc_network
probe_status 192.168.160.103 1
probe_status 192.168.112.2 0
run_helper transfer up
expect_cache 'transfer via parent' "$transfer_line" "$lan_line"
probe_status 192.168.112.2 1
run_helper transfer up
expect_cache 'no verified NAS'

# The transfer cache must be on-link. A route through a gateway, even one on
# the VLAN, excludes it before any SSH connection to that address.
reset pc enrolled
pc_network
sed -i '/^192\.168\.160\.103 /d' "$FAKE/routes"
add_route 192.168.160.103 '*' via 192.168.160.1 dev transfer src 192.168.160.10
probe_status 192.168.160.103 0
probe_status 192.168.112.2 0
run_helper bridge0 up
expect_cache 'transfer via gateway' "$lan_line"
if grep -q '^192\.168\.160\.103 ' "$FAKE/probe.log"; then
  fail 'transfer via gateway: the transfer address was probed'
fi
