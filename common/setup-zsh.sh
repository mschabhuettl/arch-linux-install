#!/usr/bin/env bash
# Run as the new desktop user. Keep normal tracking branches for omz update.
#
# Oh My Zsh and Powerlevel10k follow the install instructions of their
# projects for Oh My Zsh. zsh-autosuggestions and zsh-syntax-highlighting
# come from the Arch packages, which both projects list as a supported way
# and which pacman keeps up to date. A one-line wrapper per plugin lets
# Oh My Zsh load them by name from plugins=(...).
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
if [[ ! -d $custom/themes/powerlevel10k/.git ]]; then
  git clone --depth=1 https://github.com/romkatv/powerlevel10k.git "$custom/themes/powerlevel10k"
fi
