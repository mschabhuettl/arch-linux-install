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
checkout romkatv/powerlevel10k "$custom/themes/powerlevel10k"
checkout zsh-users/zsh-autosuggestions "$custom/plugins/zsh-autosuggestions"
checkout zsh-users/zsh-syntax-highlighting "$custom/plugins/zsh-syntax-highlighting"

# The archived Konsole profile uses this precise family name and all four styles.
font_dir="$HOME/.local/share/fonts/MesloLGS-NF"
mkdir -p "$font_dir"
media=https://raw.githubusercontent.com/romkatv/powerlevel10k-media/145eb9fbc2f42ee408dacd9b22d8e6e0e553f83d
for file in 'MesloLGS NF Regular.ttf' 'MesloLGS NF Bold.ttf' 'MesloLGS NF Italic.ttf' \
    'MesloLGS NF Bold Italic.ttf' 'MesloLGS NF License.txt'; do
  curl --fail --silent --show-error --location --retry 2 \
    --output "$font_dir/$file.tmp" "$media/${file// /%20}"
  mv -- "$font_dir/$file.tmp" "$font_dir/$file"
done
fc-cache "$font_dir"
