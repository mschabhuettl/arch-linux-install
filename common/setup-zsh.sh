#!/usr/bin/env bash
# Run as the new desktop user, mss or nee, of every included host. Keep normal
# tracking branches for omz update.
#
# Each part uses the official way of its project. Oh My Zsh has no package
# and documents its installer. zsh-autosuggestions and zsh-syntax-highlighting
# come from the Arch repositories, which both projects list. Powerlevel10k
# comes from the AUR package zsh-theme-powerlevel10k-git, which its README
# names as official; the installer builds it in the AUR stage. One-line
# wrappers and a link let Oh My Zsh load them from plugins=(...) and
# ZSH_THEME="powerlevel10k/powerlevel10k".
set -euo pipefail

# The plugins of the personal profiles replace plugins=(git) of an unchanged
# template. A .zshrc of your own stays as it is, and so does the theme.
# zsh-syntax-highlighting must come last, except for history-substring-search,
# whose README asks to load it after zsh-syntax-highlighting. Oh My Zsh ships
# both history plugins.
plugins=(
  archlinux
  colored-man-pages
  command-not-found
  common-aliases
  copypath
  copyfile
  cp
  dircycle
  dirhistory
  dirpersist
  emoji
  emoji-clock
  git
  gitfast
  history
  man
  nmap
  rand-quote
  rsync
  sudo
  tmux
  web-search
  z
  zsh-autosuggestions
  zsh-syntax-highlighting
  history-substring-search
)
# These come from Arch packages and get a one-line wrapper below. Oh My Zsh
# ships all other plugins.
packaged_plugins=(zsh-autosuggestions zsh-syntax-highlighting)

if [[ ${1:-} == --list-omz-plugins ]]; then
  # For preflight.sh, which checks that Oh My Zsh still ships these plugins.
  for plugin in "${plugins[@]}"; do
    [[ " ${packaged_plugins[*]} " == *" $plugin "* ]] || printf '%s\n' "$plugin"
  done
  exit 0
fi

cd "$HOME"
result=0
fresh=true
if [[ -e .zshrc || -L .zshrc ]]; then
  fresh=false
fi
if [[ ! -f .oh-my-zsh/oh-my-zsh.sh || ! -e .oh-my-zsh/.git ]]; then
  installer=$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)
  ZDOTDIR="$HOME" ZSH="$HOME/.oh-my-zsh" sh -c "$installer" "" --unattended --keep-zshrc
elif [[ ! -e .zshrc && ! -L .zshrc ]]; then
  # Older installs cloned the framework without creating a startup file.
  cp .oh-my-zsh/templates/zshrc.zsh-template .zshrc
fi

# Only a file that this run created, or one that still equals the template,
# is an unchanged template. A .zshrc of your own may have the same line.
unchanged=$fresh
if [[ -f .zshrc && ! -L .zshrc ]] && cmp -s .zshrc .oh-my-zsh/templates/zshrc.zsh-template; then
  unchanged=true
fi

if "$unchanged" && [[ -f .zshrc && ! -L .zshrc ]] && grep -qx 'plugins=(git)' .zshrc; then
  tmp=$(mktemp .zshrc.XXXXXX)
  trap 'rm -f -- "$tmp"' EXIT
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == 'plugins=(git)' ]]; then
      printf 'plugins=(\n'
      printf '  %s\n' "${plugins[@]}"
      printf ')\n'
    else
      printf '%s\n' "$line"
    fi
  done < .zshrc > "$tmp"
  chmod --reference=.zshrc "$tmp"
  mv -f -- "$tmp" .zshrc
elif "$fresh"; then
  # Finish the other steps, then fail, which stops the installer.
  echo 'The new ~/.zshrc has no plugins=(git) line. Set the plugin list there yourself.' >&2
  result=1
fi

custom=.oh-my-zsh/custom
for plugin in "${packaged_plugins[@]}"; do
  script=/usr/share/zsh/plugins/$plugin/$plugin.zsh
  dir=$custom/plugins/$plugin
  # Leave an existing checkout of the plugin from an earlier setup in place.
  if [[ ! -e $dir ]]; then
    [[ -r $script ]] || { echo "Missing $script. Install the $plugin package." >&2; exit 1; }
    mkdir -p "$dir"
    printf 'source %s\n' "$script" > "$dir/$plugin.plugin.zsh"
  fi
done

# The AUR stage runs after this script and installs the package that this
# link points to.
theme=$custom/themes/powerlevel10k
if [[ ! -e $theme && ! -L $theme ]]; then
  mkdir -p "$custom/themes"
  ln -s /usr/share/zsh-theme-powerlevel10k "$theme"
fi
exit "$result"
