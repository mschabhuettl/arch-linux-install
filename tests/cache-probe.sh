#!/bin/bash
# pacman expands $repo and $arch itself, and a function replaces curl.
# shellcheck disable=SC2016,SC2329
set -euo pipefail
# The installer adds the home cache to pacman.conf only if the cache answers,
# and stops if it does not.
# A local web server and a closed port stand in for the cache, with the real
# curl.

repo="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../common/lib.sh
source "$repo/common/lib.sh"
work=$(mktemp -d)
server=
cleanup() {
  if [[ -n $server ]]; then kill "$server" 2> /dev/null || true; fi
  rm -rf -- "$work"
}
trap cleanup EXIT
# The local server must not go through a proxy.
export no_proxy=127.0.0.1 NO_PROXY=127.0.0.1

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# Answers every request with 404, as a cache does for an unknown path.
cat > "$work/server.py" <<'PY'
import http.server, os, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_error(404)

httpd = http.server.HTTPServer(('127.0.0.1', 0), Handler)
with open(sys.argv[1] + '.tmp', 'w') as port:
    port.write(str(httpd.server_address[1]))
os.rename(sys.argv[1] + '.tmp', sys.argv[1])
httpd.serve_forever()
PY
python3 -I "$work/server.py" "$work/port" &
server=$!
for _ in {1..100}; do
  [[ -s $work/port ]] && break
  sleep 0.1
done
[[ -s $work/port ]] || fail 'the test server did not start'
port=$(< "$work/port")

PC_CACHE_SERVER='http://192.0.2.1:9129/repo/archlinux/$repo/os/$arch'
new_conf() {
  printf '[options]\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n\n[extra]\nInclude = /etc/pacman.d/mirrorlist\n' > "$work/pacman.conf"
  cp "$work/pacman.conf" "$work/before"
}

# A cache that answers, even with an error status, is used.
CACHE_SERVER="http://127.0.0.1:$port"'/repo/archlinux/$repo/os/$arch'
new_conf
output=$(add_cache_server_if_reachable "$work/pacman.conf" install)
[[ $(grep -c "^CacheServer = $CACHE_SERVER\$" "$work/pacman.conf") == 2 ]] ||
  fail "a reachable cache was not added: $(< "$work/pacman.conf")"
[[ -z $output ]] || fail "unexpected message for a reachable cache: $output"

# A cache that does not answer stops the installation, with a message, and
# pacman.conf stays as it was.
kill "$server"
wait "$server" 2> /dev/null || true
server=
new_conf
status=0
output=$(add_cache_server_if_reachable "$work/pacman.conf" install 2>&1) || status=$?
[[ $status == 1 ]] || fail "an unreachable cache did not stop the installer: status $status"
cmp -s "$work/pacman.conf" "$work/before" || fail "an unreachable cache was added: $(< "$work/pacman.conf")"
[[ $output == *"http://127.0.0.1:$port does not answer"* ]] || fail "missing message: $output"

# The probe gives up after three seconds on a cache that drops the packets.
curl() { printf '%s\n' "$*" > "$work/curl-args"; return 28; }
new_conf
(add_cache_server_if_reachable "$work/pacman.conf" > /dev/null 2>&1) || true
[[ $(< "$work/curl-args") == *'--connect-timeout 3 '*"http://127.0.0.1:$port/" ]] ||
  fail "unexpected probe: $(< "$work/curl-args")"
unset -f curl

# Both installation steps ask before they add the cache.
for script in 00-pre-chroot.sh 01-post-chroot.sh; do
  if grep -n '^ *add_cache_server ' "$repo/common/$script"; then
    fail "$script adds the cache without asking it"
  fi
  [[ $(grep -c '^ *add_cache_server_if_reachable ' "$repo/common/$script") == 2 ]] ||
    fail "$script does not ask the cache"
done
