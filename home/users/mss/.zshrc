if [[ -r "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh" ]]; then
  source "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh"
fi

if [[ ${HOST%%.*} == PC-Matthias ]]; then
  export PATH="$HOME/bin:$HOME/.local/bin:/usr/local/bin:$PATH"
fi

export ZSH="$HOME/.oh-my-zsh"

ZSH_THEME="powerlevel10k/powerlevel10k"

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
)

source $ZSH/oh-my-zsh.sh

[[ ! -f ~/.p10k.zsh ]] || source ~/.p10k.zsh
