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
checkout ohmyzsh/ohmyzsh .oh-my-zsh
custom=.oh-my-zsh/custom
checkout zsh-users/zsh-autosuggestions "$custom/plugins/zsh-autosuggestions"
checkout zsh-users/zsh-syntax-highlighting "$custom/plugins/zsh-syntax-highlighting"
checkout romkatv/powerlevel10k "$custom/themes/powerlevel10k"

if [[ ! -e .zshrc && ! -L .zshrc ]]; then
  cat > .zshrc <<'EOF'
export ZSH="$HOME/.oh-my-zsh"
source "$ZSH/oh-my-zsh.sh"
EOF
fi
