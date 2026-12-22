#!/bin/bash
set -euo pipefail
# Run setup-zsh.sh offline on prepared homes, read from stdin as the installer
# does, and check the plugin list it writes into ~/.zshrc.

script="$(cd "$(dirname "$0")/../common" && pwd)/setup-zsh.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# new_home NAME prepares a home with a framework checkout, which skips the
# installer, and existing plugin directories, which skip the package check.
new_home() {
  home="$work/$1"
  template="$home/.oh-my-zsh/templates/zshrc.zsh-template"
  mkdir -p "$home/.oh-my-zsh/.git" "${template%/*}" \
    "$home/.oh-my-zsh/custom/plugins/zsh-autosuggestions" \
    "$home/.oh-my-zsh/custom/plugins/zsh-syntax-highlighting"
  : > "$home/.oh-my-zsh/oh-my-zsh.sh"
  cat > "$template" <<'EOF'
export ZSH="$HOME/.oh-my-zsh"
ZSH_THEME="robbyrussell"
# Which plugins would you like to load?
plugins=(git)

source $ZSH/oh-my-zsh.sh
EOF
}

# run_setup [STATUS] runs the setup and expects STATUS, 0 by default.
run_setup() {
  local expected=${1:-0} status=0
  HOME="$home" bash -s < "$script" 2> "$work/err" || status=$?
  [[ $status == "$expected" ]] || fail "setup exited with $status instead of $expected: $(<"$work/err")"
  # The theme link comes last, so the whole script ran from stdin.
  [[ $(readlink "$home/.oh-my-zsh/custom/themes/powerlevel10k") == /usr/share/zsh-theme-powerlevel10k ]] ||
    fail 'missing Powerlevel10k link'
}

# A new account gets the template with the plugin list instead of plugins=(git).
new_home fresh
run_setup
zshrc="$home/.zshrc"
[[ ! -s $work/err ]] || fail "unexpected warning: $(<"$work/err")"
diff -u <(grep -vx 'plugins=(git)' "$template") <(sed '/^plugins=($/,/^)$/d' "$zshrc") ||
  fail 'the rest of the template changed'
# zsh parses the list as oh-my-zsh.sh would.
block=$(sed -n '/^plugins=($/,/^)$/p' "$zshrc")
# shellcheck disable=SC2016 # zsh expands $plugins
mapfile -t plugins < <(zsh -fc "$block"$'\n''print -rl -- $plugins')
[[ " ${plugins[*]} " == *' nmap '* ]] || fail 'nmap is missing from the plugins'
[[ " ${plugins[*]} " == *' history '* ]] || fail 'history is missing from the plugins'
[[ ${plugins[*]: -3} == 'zsh-autosuggestions zsh-syntax-highlighting history-substring-search' ]] ||
  fail "unexpected plugin order at the end: ${plugins[*]: -3}"
[[ $(printf '%s\n' "${plugins[@]}" | sort | uniq -d) == '' ]] || fail 'duplicate plugins'
cp "$zshrc" "$work/once"
run_setup
cmp -s "$zshrc" "$work/once" || fail 'a second run changed ~/.zshrc'

# The real installer writes its own path into the new file, which then
# differs from the template. It still gets the list. A stub stands in for the
# download and creates what the installer creates.
new_home installed
rm -r "$home/.oh-my-zsh/.git" "$home/.oh-my-zsh/oh-my-zsh.sh"
mkdir "$work/bin"
cat > "$work/bin/curl" <<'STUB'
#!/bin/sh
cat <<'INSTALLER'
mkdir "$ZSH/.git"
: > "$ZSH/oh-my-zsh.sh"
sed 's|^export ZSH=.*|export ZSH=/home/of-this-user/.oh-my-zsh|' "$ZSH/templates/zshrc.zsh-template" > "$HOME/.zshrc"
INSTALLER
STUB
chmod +x "$work/bin/curl"
PATH="$work/bin:$PATH" run_setup
[[ ! -s $work/err ]] || fail "unexpected warning: $(<"$work/err")"
grep -qx 'export ZSH=/home/of-this-user/.oh-my-zsh' "$home/.zshrc" || fail 'the installer stub did not run'
grep -qx '  zsh-syntax-highlighting' "$home/.zshrc" || fail 'the file of the installer did not get the list'

# An unchanged template from an earlier setup gets the list and keeps its mode.
new_home earlier
cp "$template" "$home/.zshrc"
chmod 640 "$home/.zshrc"
run_setup
cmp -s "$home/.zshrc" "$work/once" || fail 'the earlier template got a different list'
[[ $(stat -c %a "$home/.zshrc") == 640 ]] || fail 'the mode of ~/.zshrc changed'

# A .zshrc of your own and a linked one stay as they are.
new_home own
printf 'ZSH_THEME="powerlevel10k/powerlevel10k"\nplugins=(git docker)\n' > "$home/.zshrc"
cp "$home/.zshrc" "$work/own.zshrc"
run_setup
cmp -s "$home/.zshrc" "$work/own.zshrc" || fail 'a .zshrc of your own changed'
# Also when it has the same plugins line as the template.
new_home personal
printf 'ZSH_THEME="agnoster"\nplugins=(git)\nalias ll="ls -l"\n' > "$home/.zshrc"
cp "$home/.zshrc" "$work/personal.zshrc"
run_setup
[[ ! -s $work/err ]] || fail "unexpected warning: $(<"$work/err")"
cmp -s "$home/.zshrc" "$work/personal.zshrc" || fail 'a .zshrc of your own with plugins=(git) changed'
new_home linked
cp "$template" "$work/dotfile"
ln -s "$work/dotfile" "$home/.zshrc"
run_setup
if [[ ! -L $home/.zshrc ]] || ! cmp -s "$work/dotfile" "$template"; then
  fail 'a linked .zshrc changed'
fi

# A changed upstream template is reported, not guessed at, after the other
# steps are done.
new_home changed
sed -i 's/^plugins=(git)$/plugins=(git z)/' "$template"
run_setup 1
grep -Fq 'has no plugins=(git) line' "$work/err" || fail 'no warning for a changed template'
cmp -s "$home/.zshrc" "$template" || fail 'a changed template was modified'

# For preflight.sh, the script lists the plugins that Oh My Zsh must ship: the
# written list without the two packaged plugins. This changes nothing.
new_home list
listed=$(HOME="$home" bash "$script" --list-omz-plugins)
expected=$(printf '%s\n' "${plugins[@]}" | grep -vx -e zsh-autosuggestions -e zsh-syntax-highlighting)
[[ $listed == "$expected" ]] || fail "unexpected Oh My Zsh plugins: $listed"
[[ $(wc -l <<< "$listed") == $(( ${#plugins[@]} - 2 )) ]] || fail 'the packaged plugins are not left out'
[[ ! -e $home/.zshrc && ! -e $home/.oh-my-zsh/custom/themes ]] || fail 'listing the plugins changed the home'
