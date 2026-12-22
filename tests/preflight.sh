#!/bin/bash
set -euo pipefail
# Run preflight.sh against a local web server in place of the AUR and of
# Oh My Zsh, with a stub for pacman. curl and jq are the real ones.

repo="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
server=
cleanup() {
  if [[ -n $server ]]; then kill "$server" 2> /dev/null || true; fi
  rm -rf -- "$work"
}
trap cleanup EXIT
export FAKE="$work/fake"
www="$work/www"
mkdir -p "$work/bin" "$work/etc" "$work/tmp" "$FAKE" "$www/omz/templates" "$www/omz/tools"
# The local server must not go through a proxy.
export no_proxy=127.0.0.1 NO_PROXY=127.0.0.1

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  if [[ -s $work/out ]]; then sed 's/^/  preflight: /' "$work/out" >&2; fi
  exit 1
}

# Serves the files below $www and answers the AUR info call. Packages named
# in aur-missing are unknown to it, and aur-error makes it answer an error.
cat > "$work/server.py" <<'EOF'
import functools, http.server, json, os, sys, urllib.parse

root, fake = sys.argv[1:3]


class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def record(self):
        with open(os.path.join(fake, 'requests'), 'a') as log:
            log.write(f'{self.command} {self.path}\n')

    def do_HEAD(self):
        self.record()
        super().do_HEAD()

    def do_GET(self):
        self.record()
        url = urllib.parse.urlsplit(self.path)
        if url.path != '/rpc/v5/info':
            super().do_GET()
            return
        names = urllib.parse.parse_qs(url.query).get('arg[]', [])
        with open(os.path.join(fake, 'aur-missing')) as file:
            missing = file.read().split()
        names = [name for name in names if name not in missing]
        reply = {'resultcount': len(names), 'results': [{'Name': name} for name in names],
                 'type': 'multiinfo', 'version': 5}
        if os.path.exists(os.path.join(fake, 'aur-error')):
            reply = {'error': 'Rate limit reached', 'resultcount': 0, 'results': [],
                     'type': 'error', 'version': 5}
        body = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(Handler, directory=root))
with open(os.path.join(fake, 'port.tmp'), 'w') as port:
    port.write(str(httpd.server_address[1]))
os.rename(os.path.join(fake, 'port.tmp'), os.path.join(fake, 'port'))
httpd.serve_forever()
EOF
python3 -I "$work/server.py" "$www" "$FAKE" &
server=$!
for _ in {1..100}; do
  [[ -s $FAKE/port ]] && break
  sleep 0.1
done
[[ -s $FAKE/port ]] || fail 'the test server did not start'
port=$(<"$FAKE/port")

# A copy of the scripts that asks the local server and reads a test pacman.conf.
cp -R "$repo/common" "$repo/hosts" "$work/"
preflight="$work/common/preflight.sh"
sed -i -e "s|^pacman_conf=/etc/pacman.conf\$|pacman_conf=$work/etc/pacman.conf|" \
  -e "s|^aur_rpc=https://aur.archlinux.org/rpc/v5/info\$|aur_rpc=http://127.0.0.1:$port/rpc/v5/info|" \
  -e "s|^omz_raw=https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master\$|omz_raw=http://127.0.0.1:$port/omz|" \
  "$preflight"
if grep -n -E '^(pacman_conf|aur_rpc|omz_raw)=' "$preflight" | grep -v -E "=($work/|http://127\.0\.0\.1:$port/)"; then
  fail 'the preflight copy still uses a real path or URL'
fi

# pacman --config FILE --dbpath DIR --logfile FILE -Sy
# pacman --config FILE --dbpath DIR --logfile FILE -Sp --noconfirm --print-format %n -- PACKAGE...
# pacman --config FILE --dbpath DIR --logfile FILE --config FILE --root DIR --cachedir DIR -S --noconfirm -- PACKAGE...
# The last one is a transaction. It may only run into an empty directory and
# with a download command that fails, or it would install the packages.
cat > "$work/bin/pacman" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE/pacman.log"
operation=
while (( $# )); do
  case $1 in
    --config) config=$2; cp -- "$2" "$FAKE/pacman.conf.seen"; shift ;;
    --root) root=$2; shift ;;
    --cachedir) shift ;;
    --dbpath) [[ -d $2 ]] || { echo "error: could not find or read directory $2" >&2; exit 1; }; shift ;;
    --logfile|--print-format) shift ;;
    -Sy|-Sp|-S) operation=$1 ;;
    --noconfirm) ;;
    --) shift; break ;;
    *) echo "pacman stub: unexpected argument $1" >&2; exit 1 ;;
  esac
  shift
done
case $operation in
  -Sy)
    if [[ -e $FAKE/sync-fails ]]; then
      echo 'error: failed to synchronize all databases (failed to retrieve some files)' >&2
      exit 1
    fi ;;
  -Sp)
    printf '%s\n' "$@" > "$FAKE/targets"
    status=0
    for target in "$@"; do
      if grep -Fxq -- "$target" "$FAKE/repo-missing"; then
        echo "error: target not found: $target" >&2
        status=1
      fi
    done
    exit "$status" ;;
  -S)
    if [[ ${root-} != "$TMPDIR"/* || ! -d $root || -n $(ls -A "$root") ]] ||
      [[ $(sed -n '/^\[options\]$/{n;p;q}' "$config") != 'XferCommand = /usr/bin/false' ]]; then
      echo 'pacman stub: this transaction would install packages' >&2
      : > "$FAKE/would-install"
      exit 1
    fi
    printf '%s\n' "$@" > "$FAKE/trial-targets"
    if [[ -s $FAKE/repo-conflict ]]; then
      echo 'looking for conflicting packages...'
      echo 'error: unresolvable package conflicts detected'
      echo 'error: failed to prepare transaction (conflicting dependencies)'
      echo ":: $(< "$FAKE/repo-conflict") are in conflict"
      exit 1
    fi
    if [[ -s $FAKE/repo-providers ]]; then
      cat "$FAKE/repo-providers"
    fi
    echo 'Total Installed Size:  10.00 MiB'
    echo ':: Proceed with installation? [Y/n] '
    echo 'error: failed to commit transaction (error invoking external downloader)'
    exit 1 ;;
  *) echo 'pacman stub: no operation' >&2; exit 1 ;;
esac
EOF

# pacman-conf --config FILE --repo-list
cat > "$work/bin/pacman-conf" <<'EOF'
#!/bin/bash
[[ "$1 $3" == '--config --repo-list' ]] || exit 1
sed -n 's/^\[\(.*\)\]$/\1/p' "$2" | grep -vx options
EOF
chmod 755 "$work/bin/"*

# reset restores a world in which the preflight finds everything.
reset() {
  local plugin
  rm -rf -- "$www/omz/plugins"
  rm -f -- "$FAKE"/{requests,pacman.log,pacman.conf.seen,targets,trial-targets,sync-fails,aur-error,repo-conflict,repo-providers}
  : > "$FAKE/repo-missing"
  : > "$FAKE/aur-missing"
  printf '[options]\nArchitecture = auto\n\n[core]\nInclude = /etc/pacman.d/mirrorlist\n\n[extra]\nInclude = /etc/pacman.d/mirrorlist\n' \
    > "$work/etc/pacman.conf"
  cp "$work/etc/pacman.conf" "$work/etc/pacman.conf.orig"
  cat > "$www/omz/templates/zshrc.zsh-template" <<'EOF'
ZSH_THEME="robbyrussell"
plugins=(git)
source $ZSH/oh-my-zsh.sh
EOF
  echo '#!/bin/sh' > "$www/omz/tools/install.sh"
  while IFS= read -r plugin; do
    mkdir -p "$www/omz/plugins/$plugin"
    echo "# $plugin" > "$www/omz/plugins/$plugin/$plugin.plugin.zsh"
  done < <(bash "$repo/common/setup-zsh.sh" --list-omz-plugins)
}

# run_preflight HOST records the exit status and the output. The preflight
# creates its work directory below TMPDIR.
run_preflight() {
  status=0
  PATH="$work/bin:$PATH" TMPDIR="$work/tmp" bash "$preflight" "$1" > "$work/out" 2>&1 || status=$?
}

expect_status() {
  [[ $status == "$2" ]] || fail "$1: exit status $status, expected $2"
}

expect_output() {
  grep -Fq -- "$2" "$work/out" || fail "$1: missing output '$2'"
}

expect_untouched() {
  cmp -s "$work/etc/pacman.conf" "$work/etc/pacman.conf.orig" || fail "$1: the system pacman.conf changed"
  [[ ! -e $FAKE/would-install ]] || fail "$1: the trial transaction could have installed packages"
  [[ -z $(ls -A "$work/tmp") ]] || fail "$1: the preflight left its work directory behind"
  if grep -v -- ' --dbpath .* --logfile /dev/null ' "$FAKE/pacman.log" ||
    grep -- '--dbpath /var/lib/pacman' "$FAKE/pacman.log"; then
    fail "$1: pacman ran on the databases or the log of the system"
  fi
}

# expected_targets HOST prints the packages of both installation steps.
expected_targets() (
  HOST=$1
  # shellcheck source=../common/lib.sh
  source "$repo/common/lib.sh"
  # shellcheck source=../common/defaults.env
  source "$repo/common/defaults.env"
  # shellcheck source=/dev/null
  source "$work/hosts/$HOST.env"
  resolve_host_settings
  # shellcheck disable=SC2154 # resolve_host_settings assigns these.
  printf '%s\n' "${HOST_PACSTRAP_PKGS[@]}" "${HOST_CHROOT_PKGS[@]}"
)

# The desktop passes: all packages of both steps with multilib, yay and the
# AUR packages, the installer, the template and every plugin.
reset
run_preflight pc
expect_status 'pc' 0
expect_output 'pc' "Preflight passed for host 'pc'."
diff -u <(expected_targets pc) "$FAKE/targets" > /dev/null || fail 'pc: pacman resolved other packages'
for pkg in base linux amd-ucode acl linux-lts nvidia-open-dkms tuned virtualbox-host-dkms lib32-gamemode; do
  grep -Fxq "$pkg" "$FAKE/targets" || fail "pc: $pkg was not resolved"
done
[[ $("$work/bin/pacman-conf" --config "$FAKE/pacman.conf.seen" --repo-list | tr '\n' ' ') == 'core extra multilib ' ]] ||
  fail 'pc: pacman did not get a configuration with multilib'
grep -q -- ' -Sy$' "$FAKE/pacman.log" || fail 'pc: the databases were not downloaded'
aur_request=$(grep '^GET /rpc/v5/info?' "$FAKE/requests")
for pkg in yay plymouth-theme-arch-os zsh-theme-powerlevel10k-git ventoy-bin virtio-win ttf-ms-win11-auto; do
  [[ $aur_request == *"arg[]=$pkg"* ]] || fail "pc: the AUR was not asked for $pkg"
done
grep -Fxq 'GET /omz/templates/zshrc.zsh-template' "$FAKE/requests" || fail 'pc: the template was not downloaded'
grep -Fxq 'HEAD /omz/tools/install.sh' "$FAKE/requests" || fail 'pc: the installer was not checked'
[[ $(grep -c '^HEAD /omz/plugins/' "$FAKE/requests") == $(bash "$repo/common/setup-zsh.sh" --list-omz-plugins | wc -l) ]] ||
  fail 'pc: not every plugin was checked'
grep -Fxq 'HEAD /omz/plugins/history-substring-search/history-substring-search.plugin.zsh' "$FAKE/requests" ||
  fail 'pc: history-substring-search was not checked'
if grep -q 'zsh-autosuggestions\|zsh-syntax-highlighting' "$FAKE/requests"; then
  fail 'pc: a packaged plugin was looked up at Oh My Zsh'
fi
expect_untouched 'pc'

# The notebook has no virtio-win.
reset
run_preflight nb
expect_status 'nb' 0
if grep -q 'virtio-win' "$FAKE/requests"; then fail 'nb: the AUR was asked for virtio-win'; fi
grep -Fxq lib32-mesa "$FAKE/targets" || fail 'nb: lib32-mesa was not resolved'

# NB-Nicola: the packages of both steps with multilib, the AUR packages and
# Oh My Zsh, as for the notebook above.
reset
run_preflight nb-nee
expect_status 'nb-nee' 0
diff -u <(expected_targets nb-nee) "$FAKE/targets" > /dev/null || fail 'nb-nee: pacman resolved other packages'
for pkg in sof-firmware vulkan-intel lib32-vulkan-intel; do
  grep -Fxq "$pkg" "$FAKE/targets" || fail "nb-nee: $pkg was not resolved"
done
grep -q '^\[multilib\]' "$FAKE/pacman.conf.seen" || fail 'nb-nee: multilib was not enabled'
grep -q '^GET /rpc/v5/info?' "$FAKE/requests" || fail 'nb-nee: the AUR was not asked'
aur_request=$(grep '^GET /rpc/v5/info?' "$FAKE/requests")
[[ $aur_request == *'arg[]=ttf-ms-win11-auto'* ]] || fail 'nb-nee: the AUR was not asked for ttf-ms-win11-auto'
grep -Fxq 'GET /omz/templates/zshrc.zsh-template' "$FAKE/requests" || fail 'nb-nee: Oh My Zsh was not checked'

# A host of another user without gaming: no multilib, nothing from the AUR
# and no Oh My Zsh.
{
  cat "$repo/hosts/nb.env"
  printf '%s\n' 'USERNAME="guest"' 'GAMING=0' 'PLYMOUTH=0' 'EXTRA_PKGS=(sof-firmware)' 'AUR_PKGS=()'
} > "$work/hosts/plain.env"
reset
run_preflight plain
expect_status 'plain' 0
diff -u <(expected_targets plain) "$FAKE/targets" > /dev/null || fail 'plain: pacman resolved other packages'
if grep -q '^\[multilib\]' "$FAKE/pacman.conf.seen"; then fail 'plain: multilib was enabled'; fi
[[ ! -e $FAKE/requests ]] || fail 'plain: the preflight asked the AUR or Oh My Zsh'

# A pacman.conf that already has multilib keeps one section.
reset
printf '\n[multilib]\nInclude = /etc/pacman.d/mirrorlist\n' >> "$work/etc/pacman.conf"
run_preflight pc
expect_status 'multilib present' 0
[[ $(grep -c '^\[multilib\]' "$FAKE/pacman.conf.seen") == 1 ]] || fail 'multilib present: section added twice'

# A package that left the repositories. The other checks still run.
reset
printf 'vice\nfeishin\n' > "$FAKE/repo-missing"
run_preflight pc
expect_status 'repo package' 1
expect_output 'repo package' 'error: target not found: vice'
expect_output 'repo package' 'error: target not found: feishin'
expect_output 'repo package' "Preflight failed for host 'pc'. No disk was touched."
grep -q '^GET /rpc/v5/info?' "$FAKE/requests" || fail 'repo package: the AUR check did not run'
grep -q '^HEAD /omz/' "$FAKE/requests" || fail 'repo package: the Oh My Zsh check did not run'
expect_untouched 'repo package'

# Two packages that cannot be installed together, which --print does not see.
reset
echo 'tlp-1.11.0-1 and tuned-2.29.0-1' > "$FAKE/repo-conflict"
run_preflight nb
expect_status 'conflict' 1
expect_output 'conflict' 'Preflight: pacman cannot install the repository packages together:'
expect_output 'conflict' ':: tlp-1.11.0-1 and tuned-2.29.0-1 are in conflict'
expect_output 'conflict' "Preflight failed for host 'nb'. No disk was touched."
diff "$FAKE/targets" "$FAKE/trial-targets" || fail 'conflict: the trial transaction has other packages'
expect_untouched 'conflict'

# A dependency that several packages provide and none of the lists names.
# The installation would take whatever pacman offers first.
reset
printf '%s\n' ':: There are 128 providers available for tessdata:' ':: Repository extra' \
  '   1) tesseract-data-afr  2) tesseract-data-amh  3) tesseract-data-ara' '' \
  'Enter a number (default=1): ' > "$FAKE/repo-providers"
run_preflight nb
expect_status 'providers' 1
expect_output 'providers' 'Preflight: pacman would ask which of several packages to take.'
expect_output 'providers' ':: There are 128 providers available for tessdata:'
expect_output 'providers' '   1) tesseract-data-afr  2) tesseract-data-amh  3) tesseract-data-ara'
expect_untouched 'providers'

# The databases cannot be downloaded.
reset
: > "$FAKE/sync-fails"
run_preflight nb
expect_status 'no databases' 1
expect_output 'no databases' 'Preflight: cannot download the package databases:'
expect_output 'no databases' 'failed to synchronize all databases'
[[ ! -e $FAKE/targets ]] || fail 'no databases: packages were resolved anyway'

# Packages that left the AUR, yay included.
reset
printf 'yay\nventoy-bin\n' > "$FAKE/aur-missing"
run_preflight nb
expect_status 'AUR package' 1
expect_output 'AUR package' 'Preflight: not in the AUR: yay ventoy-bin'

# The AUR answers with an error, or not at all.
reset
: > "$FAKE/aur-error"
run_preflight nb
expect_status 'AUR error' 1
expect_output 'AUR error' 'Preflight: unexpected answer from the AUR:'
expect_output 'AUR error' 'Rate limit reached'
reset
sed -i 's|^aur_rpc=.*|aur_rpc=http://127.0.0.1:1/rpc/v5/info|' "$preflight"
run_preflight nb
sed -i "s|^aur_rpc=.*|aur_rpc=http://127.0.0.1:$port/rpc/v5/info|" "$preflight"
expect_status 'AUR unreachable' 1
expect_output 'AUR unreachable' 'Preflight: cannot query the AUR'

# Oh My Zsh changed its template, so setup-zsh.sh would find no line to replace.
reset
sed -i 's/^plugins=(git)$/plugins=(git z)/' "$www/omz/templates/zshrc.zsh-template"
run_preflight nb
expect_status 'template' 1
expect_output 'template' 'the Oh My Zsh template has no plugins=(git) line'

# Oh My Zsh dropped a plugin, or its installer.
reset
rm -r "$www/omz/plugins/emoji-clock"
run_preflight nb
expect_status 'plugin' 1
expect_output 'plugin' 'Oh My Zsh does not serve plugins/emoji-clock/emoji-clock.plugin.zsh (HTTP status 404).'
[[ $(grep -c 'does not serve' "$work/out") == 1 ]] || fail 'plugin: other files were reported too'
reset
rm "$www/omz/tools/install.sh"
run_preflight nb
expect_status 'installer' 1
expect_output 'installer' 'Oh My Zsh does not serve tools/install.sh (HTTP status 404).'

# Oh My Zsh cannot be reached.
reset
sed -i 's|^omz_raw=.*|omz_raw=http://127.0.0.1:1/omz|' "$preflight"
run_preflight nb
sed -i "s|^omz_raw=.*|omz_raw=http://127.0.0.1:$port/omz|" "$preflight"
expect_status 'Oh My Zsh unreachable' 1
expect_output 'Oh My Zsh unreachable' 'Preflight: cannot download the Oh My Zsh template'

# An unknown host and a missing argument.
run_preflight laptop
expect_status 'unknown host' 1
expect_output 'unknown host' "Unknown host 'laptop'"
status=0
PATH="$work/bin:$PATH" TMPDIR="$work/tmp" bash "$preflight" > "$work/out" 2>&1 || status=$?
expect_status 'no argument' 1
expect_output 'no argument' 'usage: preflight.sh <host>'
