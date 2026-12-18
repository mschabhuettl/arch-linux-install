#!/usr/bin/env bash
# Run as the new desktop user. Keep normal tracking branches for omz update.
#
# Each part uses the official way of its project. Oh My Zsh has no package
# and documents its installer. zsh-autosuggestions and zsh-syntax-highlighting
# come from the Arch repositories, which both projects list. Powerlevel10k
# comes from the AUR package zsh-theme-powerlevel10k-git, which its README
# names as official; the installer builds it in the AUR stage. One-line
# wrappers and a link let Oh My Zsh load them from plugins=(...) and
# ZSH_THEME="powerlevel10k/powerlevel10k".
set -euo pipefail
cd "$HOME"
if [[ ! -f .oh-my-zsh/oh-my-zsh.sh || ! -e .oh-my-zsh/.git ]]; then
  installer=$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)
  ZDOTDIR="$HOME" ZSH="$HOME/.oh-my-zsh" sh -c "$installer" "" --unattended --keep-zshrc
elif [[ ! -e .zshrc && ! -L .zshrc ]]; then
  # Older installs cloned the framework without creating a startup file.
  cp .oh-my-zsh/templates/zshrc.zsh-template .zshrc
fi

custom=.oh-my-zsh/custom
for plugin in zsh-autosuggestions zsh-syntax-highlighting; do
  script=/usr/share/zsh/plugins/$plugin/$plugin.zsh
  dir=$custom/plugins/$plugin
  # Leave an existing checkout of the plugin from an earlier setup in place.
  if [[ ! -e $dir ]]; then
    [[ -r $script ]] || { echo "Missing $script. Install the $plugin package." >&2; exit 1; }
    mkdir -p "$dir"
    printf 'source %s\n' "$script" > "$dir/$plugin.plugin.zsh"
  fi
done

# The AUR stage runs after this script. The link works once the package is
# installed, so a failed AUR build only needs the package installed later.
theme=$custom/themes/powerlevel10k
if [[ ! -e $theme && ! -L $theme ]]; then
  mkdir -p "$custom/themes"
  ln -s /usr/share/zsh-theme-powerlevel10k "$theme"
fi
