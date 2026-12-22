#!/bin/bash
set -euo pipefail
# Start nas/identity-sshd with the local OpenSSH on a free port and check it
# with the NAS verifier: its pin matches, another pin does not, logins fail.

root="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
pid=
cleanup() {
  if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; fi
  rm -rf -- "$work"
}
trap cleanup EXIT

if ! command -v sshd >/dev/null; then
  echo 'Skipping: sshd is not installed.' >&2
  exit 0
fi
port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
IDENTITY_DIR="$work" IDENTITY_PORT="$port" bash "$root/nas/identity-sshd" > "$work/log" 2>&1 &
pid=$!
for _ in $(seq 50); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then break; fi
  if ! kill -0 "$pid" 2>/dev/null; then
    if grep -q 'supports no hybrid post-quantum host key' "$work/log"; then
      echo 'Skipping: this OpenSSH supports no hybrid post-quantum host key.' >&2
      exit 0
    fi
    cat "$work/log" >&2
    exit 1
  fi
  sleep 0.1
done

pin=$(grep -m1 -o 'SHA256:[A-Za-z0-9+/]*' "$work/log")
check() {
  local expected=$1 result=0
  printf '%s\n' "$2" | python3 -I "$root/common/verify-nas-host-key" 127.0.0.1 "$port" || result=$?
  if (( result != expected )); then
    printf '%s: expected exit %s, got %s\n' "$3" "$expected" "$result" >&2
    exit 1
  fi
}
check 0 "$pin" 'pinned container key'
check 2 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' 'other pin'

# Without ML-DSA in python-cryptography the container's hybrid keys cannot be
# checked. The verifier must fail and say why.
result=0
hint=$(printf '%s\n' "$pin" | python3 -IB -c '
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("verifier", sys.argv[1])
verifier = importlib.util.module_from_spec(importlib.util.spec_from_loader("verifier", loader))
loader.exec_module(verifier)
verifier.mldsa = None
verifier.main(["verify-nas-host-key", "127.0.0.1", sys.argv[2]])
' "$root/common/verify-nas-host-key" "$port" 2>&1) || result=$?
if (( result != 1 )) || [[ $hint != *'lacks ML-DSA'* ]]; then
  printf 'without ML-DSA: expected exit 1 with a hint, got %s: %s\n' "$result" "$hint" >&2
  exit 1
fi

# An empty method list in the refusal means the server offers no way to log in.
denied=$(ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -p "$port" "$(id -un)@127.0.0.1" true 2>&1 || true)
if [[ $denied != *'Permission denied ().'* ]]; then
  printf 'The container offers a login: %s\n' "$denied" >&2
  exit 1
fi
