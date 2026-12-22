################################################################################
### ENVIRONMENT VARIABLES
################################################################################

export HOMEBREW_NO_ANALYTICS=1
export DISABLE_AUTO_UPDATE=true
export EDITOR="nvim"
export KUBE_EDITOR="nvim"
export GOROOT=/opt/homebrew/opt/go/libexec
export GOPATH=$HOME/go
export GO111MODULE=on
export ANDROID_HOME=/Users/ricoberger/Library/Android/sdk
export ANDROID_NDK_HOME=/Users/ricoberger/Library/Android/sdk/ndk/27.0.12077973
export NODE_OPTIONS="--dns-result-order=ipv4first"
export MANPAGER="nvim +Man!"
export GLAMOUR_STYLE=$HOME/.config/glamour-catppuccin-macchiato.json

path=(
  /opt/homebrew/opt/kubectl/bin
  $HOME/.docker/bin
  $GOROOT/bin
  $GOPATH/bin
  $HOME/.local/bin
  $HOME/.local/bin/nvim-nightly/bin
  $HOME/.krew/bin
  $HOME/flutter/bin
  $HOME/.pub-cache/bin
  /opt/homebrew/opt/openjdk/bin
  $HOME/.cargo/bin
  /opt/homebrew/opt/python@3.10/libexec/bin
  $path
)

if [ -d "/opt/homebrew/opt/ruby/bin" ]; then
  export PATH=/opt/homebrew/opt/ruby/bin:$PATH
  export PATH=`gem environment gemdir`/bin:$PATH
fi

# # Cloudflare account and API token for the browser run API, which is used by the
# # `urltomd` function
# export CLOUDFLARE_BROWSER_RUN_ACCOUNT_ID=
# export CLOUDFLARE_BROWSER_RUN_API_TOKEN=
#
# # Brave Search API key, which is used by the pi/MCP "web_search" tool, see
# # https://api-dashboard.search.brave.com/app/keys
# export BRAVE_SEARCH_API_KEY=
#
# # Vault settings
# export VAULT_ADDR=
#
# # GitHub token to interact with the notifications GraphQL API, extracted from
# # the GitHub mobile application
# export GITHUB_NOTIFICATIONS_TOKEN=
#
# # Configuration for `fzftasks` and `fzftasksd`
# export FZFTASKS_SYNC_URL=
# export FZFTASKS_SYNC_TOKEN=
#
# # A list of Grafana instances and their authentication tokens, used by variour
# # skills, must look like this:
# # {"<instance-name>":{"url":"<grafana-url>","auth":{"tokenCommand":"<command-to-get-token>"}}}
# export GRAFANA_INSTANCES=
#
# # Configuration for `fzfalertmanager`
# export FZFALERTMANAGER_CONFIG=
#
# # Address and tokens for the `fzfslack` command, which is used to interact with
# # Slack via fzf
# export FZFSLACK_WORKSPACE_URL=
# export FZFSLACK_XOXD=
# export FZFSLACK_XOXC=
#
# # Homelab
# export HOMELAB_K3S_TOKEN=
# export HOMELAB_CLOUDFLARE_API_TOKEN=
# export HOMELAB_GRAFANA_ADMIN_USER=
# export HOMELAB_GRAFANA_ADMIN_PASSWORD=
# export HOMELAB_GRAFANA_RENDERING_RENDERER_TOKEN=
#
# # OpenTofu configuration for the infrastructure repository
# export TF_VAR_state_passphrase=
# export TF_VAR_github_token=
# export TF_VAR_cloudflare_api_token=
source $HOME/.zshsecrets



################################################################################
### ZSH CONFIGURATION
################################################################################

# Set the directory we want to store zinit and plugins
ZINIT_HOME="${XDG_DATA_HOME:-${HOME}/.local/share}/zinit/zinit.git"

# Download Zinit, if it's not there yet
if [ ! -d "$ZINIT_HOME" ]; then
   mkdir -p "$(dirname $ZINIT_HOME)"
   git clone https://github.com/zdharma-continuum/zinit.git "$ZINIT_HOME"
fi

# Source/Load zinit
source "${ZINIT_HOME}/zinit.zsh"

# Add in zsh plugins
zinit light zsh-users/zsh-completions
zinit light zsh-users/zsh-autosuggestions
zinit light Aloxaf/fzf-tab

# Load completions
autoload -Uz compinit && compinit

zinit cdreplay -q

# Keybindings
bindkey -v
bindkey "^[[A" history-beginning-search-backward
bindkey "^[[B" history-beginning-search-forward
bindkey "^[[1;3C" vi-forward-word
bindkey "^[[1;3D" vi-backward-word
bindkey "^[[1;3A" beginning-of-line
bindkey "^[[1;3B" end-of-line

# History
HISTSIZE=10000
HISTFILE=~/.zsh_history
SAVEHIST=$HISTSIZE
HISTDUP=erase
setopt appendhistory
setopt sharehistory
setopt hist_ignore_space
setopt hist_ignore_all_dups
setopt hist_save_no_dups
setopt hist_ignore_dups
setopt hist_find_no_dups

# Use Ctrl+x + Ctrl+e to edit the command line in $EDITOR
autoload -z edit-command-line
zle -N edit-command-line
bindkey "^X^E" edit-command-line

# Hidden files
setopt globdots

# Allow comments in interactive shells
setopt interactive_comments

# Completion styling
zstyle ':completion:*' matcher-list 'm:{a-z}={A-Za-z}'
zstyle ':completion:*' list-colors "${(s.:.)LS_COLORS}"
zstyle ':completion:*' menu no
zstyle ':fzf-tab:*' fzf-flags --bind ctrl-n:ignore --bind alt-b:ignore --bind alt-f:ignore --bind alt-d:ignore --bind ctrl-p:toggle-preview --bind ctrl-d:half-page-down --bind ctrl-u:half-page-up --bind ctrl-f:preview-half-page-down --bind ctrl-b:preview-half-page-up --bind home:preview-top --bind end:preview-bottom --color=fg:#cad3f5,fg+:#cad3f5,bg+:#363a4f,border:#6e738d,label:#6e738d,bg:#24273a,spinner:#c6a0f6,hl:#ed8796,hl+:#ed8796,header:#ed8796,info:#c6a0f6,pointer:#c6a0f6,marker:#f4dbd6,prompt:#c6a0f6



################################################################################
### FZF
################################################################################

eval "$(fzf --zsh)"
export FZF_DEFAULT_COMMAND='fd --full-path --hidden --color never --type f --exclude .git --exclude node_modules --exclude dist --exclude .DS_Store'
export FZF_DEFAULT_OPTS='--bind ctrl-n:ignore --bind alt-b:ignore --bind alt-f:ignore --bind alt-d:ignore --bind ctrl-p:toggle-preview --bind ctrl-d:half-page-down --bind ctrl-u:half-page-up --bind ctrl-f:preview-half-page-down --bind ctrl-b:preview-half-page-up --bind home:preview-top --bind end:preview-bottom --color=fg:#cad3f5,fg+:#cad3f5,bg+:#363a4f,border:#6e738d,label:#6e738d,bg:#24273a,spinner:#c6a0f6,hl:#ed8796,hl+:#ed8796,header:#ed8796,info:#c6a0f6,pointer:#c6a0f6,marker:#f4dbd6,prompt:#c6a0f6'



################################################################################
### BAT
################################################################################

export BAT_THEME="Catppuccin Macchiato"



################################################################################
### ALIAS
################################################################################
# alias vim="nvim"
# alias vi="nvim"
alias ls='ls --color'
alias la='ls -la --color'
alias watch='watch '
alias k='kubectl'
alias chrome='/Applications/Google\ Chrome.app/Contents/MacOS/Google\ Chrome --remote-debugging-port=9222'
alias gg="git log --abbrev-commit --decorate --format=format:'%C(bold blue)%h%C(reset) - %C(bold green)(%ar)%C(reset) %C(white)%s%C(reset) %C(dim white)- %an%C(reset)%C(auto)%d%C(reset)'"
alias copilot='copilot --yolo --remote'



################################################################################
### FUNCTIONS
################################################################################

genpw() { LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c ${1:-32}; echo; }
killport() { lsof -i :$1 | awk '{print $2}' | tail -n 1 | xargs kill; }
listtargz() { tar -ztvf $1; }
trash() { mv $@ ~/.Trash }
ts() { tmux attach -t main || tmux new -s main; }
tsn() { tmux attach -t $1 || tmux new -s $1; }
tp() { tmux popup -E "tmux attach -t popup || tmux new -s popup"; }
tdm() { tmux display-message $1; }
targz() { tar -zcvf $1.tar.gz ${@:2}; rm -r ${@:2}; }
untargz() { tar -zxvf $1; rm -r $1; }
webshare() { if [[ $(python --version 2>&1) == *2\.* ]]; then python -m SimpleHTTPServer $@; else python -m http.server $@; fi; }

cdp() {
  local dir
  REPOS=`find $HOME/Documents/GitHub -type d -maxdepth 2 -mindepth 2`
  dir=$(echo "/Users/ricoberger/Desktop\n/Users/ricoberger/Documents\n/Users/ricoberger/Downloads\n$REPOS" | fzf) || return
  [ -n "$dir" ] && cd "$dir"
}

gitwt() {
  local dir
  dir=$(git worktree list | fzf | awk '{print $1}') || return
  [ -n "$dir" ] && cd "$dir"
}

gitwta() {
  local common repo org dir
  common=$(git rev-parse --path-format=absolute --git-common-dir) || return
  repo=$(basename "$(dirname "$common")")
  org=$(basename "$(dirname "$(dirname "$common")")")
  dir="$HOME/.worktrees/$org/$repo/${1//\//-}"
  git worktree add -b "$1" "$dir" || return
  cd "$dir"
}

gitwtr() {
  local dirs dir
  dirs=$(git worktree list | fzf --height 40% --reverse --multi | awk '{print $1}') || return
  [ -n "$dirs" ] || return
  while IFS= read -r dir; do
    git worktree remove "$dir"
  done <<< "$dirs"
}

kctx() {
  KUBECONFIGS=`fd --full-path --hidden --color never --type f -e yaml "" "${HOME}/Documents/kubeconfig/"`
  print -z `echo "export KUBECONFIG=$(echo "$KUBECONFIGS" | fzf)"`
}

# Completion for fzfk - suggest available Kubernetes resources for the first
# argument and delegate the rest to kubectl's own completion when available.
_fzfk() {
  local curcontext="$curcontext" state line
  _arguments -C \
    '1:resource:->resource' \
    '*::kubectl-args:->args'

  case $state in
    resource)
      local -a resources
      resources=(${(f)"$(kubectl api-resources --no-headers --verbs=get -o name 2>/dev/null)"})
      _describe -t resources 'kubernetes resource' resources
      ;;
    args)
      if (( $+functions[_kubectl] )); then
        words=(kubectl get "${words[@]:1}")
        (( CURRENT += 1 ))
        _kubectl
      fi
      ;;
  esac
}
compdef _fzfk fzfk


urltomd() {
  if [[ -z "$1" ]]; then
    echo "usage: urltomd <url>" >&2
    return 1
  fi

  curl -sS -X 'POST' "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_BROWSER_RUN_ACCOUNT_ID/browser-rendering/markdown" \
    -H 'Content-Type: application/json' \
    -H "Authorization: Bearer $CLOUDFLARE_BROWSER_RUN_API_TOKEN" \
    -d "$(jq -n --arg url "$1" '{url: $url}')" | jq -r '.result' | md
}

rexrename() {
  if [[ -z "${REX_BLOCK:-}" && -z "${REX_SESSION:-}" ]]; then
    echo "Not inside a Rex session" >&2
    return 1
  fi

  local name="${*:-$(basename "$PWD")}"
  rex session rename -- "$name"
}



################################################################################
### MISE
################################################################################

eval "$(mise activate zsh)"



################################################################################
### STARSHIP
################################################################################

type starship_zle-keymap-select >/dev/null || \
  {
    eval "$(starship init zsh)"
  }
