#!/bin/bash
set -euo pipefail
# Check the post-quantum NAS host key verifier against signatures made by the
# local OpenSSH. Needs ssh-keygen 10.6 or later and python-paramiko.

probe="$(cd "$(dirname "$0")/../common" && pwd)/verify-nas-host-key"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

if ! ssh-keygen -q -t mldsa44-ed25519 -N '' -C test -f "$work/key" 2>/dev/null; then
  echo 'Skipping: this ssh-keygen cannot create ssh-mldsa44-ed25519 keys.' >&2
  exit 0
fi
printf 'stand-in for a key exchange hash\n' > "$work/data"
ssh-keygen -q -Y sign -n test -f "$work/key" "$work/data"
ssh-keygen -E sha256 -lf "$work/key.pub" | cut -d' ' -f2 > "$work/fingerprint"

python3 -I - "$probe" "$work" <<'PY'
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
work = Path(sys.argv[2])

assert probe.key_types()[0] == probe.PQ_KEY, "the post-quantum host key is not preferred"
blob = base64.b64decode((work / "key.pub").read_text().split()[1])
key = probe.MLDSA44Ed25519Key(Message(blob))
assert key.asbytes() == blob, "the host key does not round-trip"
assert key.fingerprint == (work / "fingerprint").read_text().strip(), "fingerprint differs from ssh-keygen"

# PROTOCOL.sshsig: the composite algorithm that signs the key exchange hash
# signs this blob, so OpenSSH's file signature exercises the same verification.
armor = (work / "data.sig").read_text().splitlines()[1:-1]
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
signed.add_string(hashlib.new(hash_name, (work / "data").read_bytes()).digest())
signed = signed.asbytes()


def verifies(data, sig):
    return key.verify_ssh_sig(data, Message(sig))


def flipped(data, offset):
    data = bytearray(data)
    data[offset] ^= 1
    return bytes(data)


start = 4 + len(probe.PQ_KEY) + 4
assert verifies(signed, signature), "a valid OpenSSH signature was rejected"
assert not verifies(signed, flipped(signature, start + 100)), "a broken ML-DSA-44 part was accepted"
assert not verifies(signed, flipped(signature, start + probe.MLDSA_SIGNATURE + 10)), "a broken Ed25519 part was accepted"
assert not verifies(flipped(signed, len(signed) - 1), signature), "a signature for other data was accepted"
assert not verifies(signed, signature + b"\0"), "trailing signature data was accepted"
PY
