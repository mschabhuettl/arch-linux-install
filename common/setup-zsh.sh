#!/usr/bin/env bash
# Run as the new desktop user. Keep normal tracking branches for omz update.
set -euo pipefail
cd "$HOME"
checkout() {
  local repo=$1 dest=$2
  if [[ ! -d "$dest/.git" ]]; then
    git clone --depth=1 "https://github.com/$repo.git" "$dest"
  fi
}
if [[ ! -f .oh-my-zsh/oh-my-zsh.sh || ! -e .oh-my-zsh/.git ]]; then
  installer=$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)
  ZDOTDIR="$HOME" ZSH="$HOME/.oh-my-zsh" sh -c "$installer" "" --unattended --keep-zshrc
elif [[ ! -e .zshrc && ! -L .zshrc ]]; then
  # Older installs cloned the framework without creating a startup file.
  cp .oh-my-zsh/templates/zshrc.zsh-template .zshrc
fi

custom=.oh-my-zsh/custom
checkout zsh-users/zsh-autosuggestions "$custom/plugins/zsh-autosuggestions"
checkout zsh-users/zsh-syntax-highlighting "$custom/plugins/zsh-syntax-highlighting"
checkout romkatv/powerlevel10k "$custom/themes/powerlevel10k"
