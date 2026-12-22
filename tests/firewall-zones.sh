#!/bin/bash
set -euo pipefail
# The firewall of each host. firewalld blocks the mDNS of Avahi unless the
# zone of a network allows it. pc allows it on its LAN connection only, in
# the home zone, and the notebooks get no change to the firewall at all.

repo="$(cd "$(dirname "$0")/.." && pwd)"
pc="$repo/system/hosts/pc"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# zone FILE WHAT prints the interfaces or services of a zone file.
zone() {
  grep -o "<$2 name=\"[^\"]*\"/>" "$1" | cut -d'"' -f2 | sort | tr '\n' ' '
}

# The zone files of pc are the only ones, and no other element opens a port.
[[ $(cd "$repo/system" && find . -path '*firewalld*' -type f | sort | tr '\n' ' ') == \
  './hosts/pc/firewalld/zones/home.xml ./hosts/pc/firewalld/zones/public.xml ' ]] ||
  fail 'unexpected firewalld files'
for name in home public; do
  ! grep -q -E '<(port|source|source-port|protocol|rule|masquerade|forward-port)\b' "$pc/firewalld/zones/$name.xml" ||
    fail "the $name zone of pc has more than interfaces and services"
done
[[ $(zone "$pc/firewalld/zones/home.xml" service) == 'mdns ssh ' ]] ||
  fail "unexpected services in the home zone of pc: $(zone "$pc/firewalld/zones/home.xml" service)"
[[ $(zone "$pc/firewalld/zones/public.xml" service) == 'ssh ' ]] ||
  fail "unexpected services in the public zone of pc: $(zone "$pc/firewalld/zones/public.xml" service)"

# The home zone holds the interface that carries the LAN address: the
# bridge, not its port. Traffic through a bridge port reaches the firewall
# under the name of the bridge.
connections="$pc/NetworkManager/system-connections"
[[ $(zone "$pc/firewalld/zones/home.xml" interface) == 'bridge0 ' ]] ||
  fail "unexpected interfaces in the home zone of pc: $(zone "$pc/firewalld/zones/home.xml" interface)"
[[ $(zone "$pc/firewalld/zones/public.xml" interface) == 'enp5s0 ' ]] ||
  fail "unexpected interfaces in the public zone of pc: $(zone "$pc/firewalld/zones/public.xml" interface)"
grep -Fxq 'controller=bridge0' "$connections/enp5s0-bridge.nmconnection" ||
  fail 'enp5s0 is no port of bridge0'
grep -Fxq 'method=auto' "$connections/bridge0.nmconnection" || fail 'bridge0 does not take the LAN address'
# NetworkManager puts an interface into the zone of its profile, and into
# the default zone without one. The profile must name the same zone.
for file in "$connections"/*.nmconnection; do
  expected=''
  case "${file##*/}" in
    bridge0.nmconnection) expected='zone=home' ;;
    enp5s0-bridge.nmconnection) expected='zone=public' ;;
  esac
  [[ $(grep '^zone=' "$file" || true) == "$expected" ]] ||
    fail "${file##*/}: expected '$expected', found '$(grep '^zone=' "$file" || true)'"
done

# The installer itself adds no service or port to a zone, on any host.
! grep -n -E 'add-(service|port|source|rich-rule)|firewall-cmd' "$repo"/common/*.sh ||
  fail 'the installer opens the firewall'
