#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Signs a catalogue: sign.sh dist/catalogue.json  ->  dist/catalogue.json.sig = {"format":1,"keyId":"<16 hex>","alg":"Ed25519","sig":"<base64 of the raw 64 bytes>"}.
# The key is a file on the signer's machine, owner-only (the default path is only a convention): $MODCRON_SIGNING_KEY or ~/.modcron-signing/catalogue-ed25519.pem. It never leaves it.
set -euo pipefail
CAT="${1:?usage: sign.sh catalogue.json}"
KEY="${MODCRON_SIGNING_KEY:-$HOME/.modcron-signing/catalogue-ed25519.pem}"
[ -f "$KEY" ] || { echo "sign.sh: no signing key at $KEY" >&2; exit 1; }
[ "$(stat -c %a "$KEY")" = "600" ] || { echo "sign.sh: $KEY must be mode 600" >&2; exit 1; }
KID="$(openssl pkey -in "$KEY" -pubout -outform DER | tail -c 32 | sha256sum | cut -c1-16)"
grep -q "\"signedBy\": \"$KID\"" "$CAT" || { echo "sign.sh: $CAT says it is signed by another key than $KID" >&2; exit 1; }
SIG="$(openssl pkeyutl -sign -rawin -inkey "$KEY" -in "$CAT" | base64 -w0)"
printf '{"format":1,"keyId":"%s","alg":"Ed25519","sig":"%s"}\n' "$KID" "$SIG" > "$CAT.sig"
echo "signed $CAT with key $KID"
