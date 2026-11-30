# Prefer systemd user ssh-agent socket if available
if [ -n "$XDG_RUNTIME_DIR" ]; then
  sock="$XDG_RUNTIME_DIR/ssh-agent.socket"
  if [ -S "$sock" ] && { [ -z "${SSH_AUTH_SOCK:-}" ] || [ ! -S "${SSH_AUTH_SOCK:-}" ]; }; then
    export SSH_AUTH_SOCK="$sock"
  fi
fi
