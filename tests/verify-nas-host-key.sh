#!/bin/bash
set -euo pipefail
# Check the hybrid post-quantum host key verifier against signatures made by
# the local OpenSSH. Key types this ssh-keygen cannot create are skipped.

probe="$(cd "$(dirname "$0")/../common" && pwd)/verify-nas-host-key"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

tested=0
for type in mldsa87-p384 mldsa44-ed25519; do
  if ! ssh-keygen -q -t "$type" -N '' -C test -f "$work/$type" 2>/dev/null; then
    echo "Skipping ssh-$type: this ssh-keygen cannot create it." >&2
    continue
  fi
  printf 'stand-in for a key exchange hash\n' > "$work/$type.data"
  ssh-keygen -q -Y sign -n test -f "$work/$type" "$work/$type.data"
  ssh-keygen -E sha256 -lf "$work/$type.pub" | cut -d' ' -f2 > "$work/$type.fp"

  python3 -IB - "$probe" "$work" "$type" <<'PY'
import base64
import hashlib
import importlib.machinery
import importlib.util
import sys
from pathlib import Path

loader = importlib.machinery.SourceFileLoader("probe", sys.argv[1])
probe = importlib.util.module_from_spec(importlib.util.spec_from_loader("probe", loader))
loader.exec_module(probe)
Message = probe.paramiko.Message
work, base = Path(sys.argv[2]), sys.argv[3]
name = "ssh-" + base
key_type = next(key for key in probe.HYBRID_KEYS if key.name == name)

strongest_first = tuple(key.name for key in probe.HYBRID_KEYS) + ("ssh-ed25519",)
assert probe.key_types() == strongest_first, f"unexpected host key order {probe.key_types()}"
blob = base64.b64decode((work / f"{base}.pub").read_text().split()[1])
key = key_type(Message(blob))
assert key.asbytes() == blob, "the host key does not round-trip"
assert key.fingerprint == (work / f"{base}.fp").read_text().strip(), "fingerprint differs from ssh-keygen"

# PROTOCOL.sshsig: the composite algorithm that signs the key exchange hash
# signs this blob, so OpenSSH's file signature exercises the same verification.
armor = (work / f"{base}.data.sig").read_text().splitlines()[1:-1]
sshsig = Message(base64.b64decode("".join(armor)))
assert sshsig.get_bytes(6) == b"SSHSIG" and sshsig.get_int() == 1
assert sshsig.get_binary() == blob
namespace, reserved, hash_name = sshsig.get_binary(), sshsig.get_binary(), sshsig.get_text()
signature = sshsig.get_binary()
signed = Message()
signed.add_bytes(b"SSHSIG")
signed.add_string(namespace)
signed.add_string(reserved)
signed.add_string(hash_name)
signed.add_string(hashlib.new(hash_name, (work / f"{base}.data").read_bytes()).digest())
signed = signed.asbytes()


def verifies(data, sig):
    return key.verify_ssh_sig(data, Message(sig))


def flipped(data, offset):
    data = bytearray(data)
    data[offset] ^= 1
    return bytes(data)


start = 4 + len(name) + 4
assert verifies(signed, signature), f"{name}: a valid OpenSSH signature was rejected"
assert not verifies(signed, flipped(signature, start + 100)), f"{name}: a broken ML-DSA part was accepted"
assert not verifies(signed, flipped(signature, start + key.mldsa_signature + 10)), f"{name}: a broken classical part was accepted"
assert not verifies(flipped(signed, len(signed) - 1), signature), f"{name}: a signature for other data was accepted"
assert not verifies(signed, signature + b"\0"), f"{name}: trailing signature data was accepted"
PY
  tested=$((tested + 1))
done
if (( tested == 0 )); then
  echo 'Skipping: this ssh-keygen creates no hybrid post-quantum keys.' >&2
fi
