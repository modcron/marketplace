#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Re-signs and publishes the catalogue from the current entries (new sequence, new expiry), keeps it in history/, and checks it from outside.
# Used every week (before the catalogue expires) and by hand after an entry changed.
#   scripts/republish.sh --dry-run      build, sign and verify under /tmp; nothing is uploaded or committed
#   scripts/republish.sh --publish      upload to the `catalogue` release of modcron/marketplace, commit history/ and push
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"; cd "$HERE"
MODE="${1:-}"; [ "$MODE" = --dry-run ] || [ "$MODE" = --publish ] || { echo "usage: republish.sh --dry-run|--publish" >&2; exit 2; }
KEY="${MODCRON_SIGNING_KEY:-$HOME/.modcron-signing/catalogue-ed25519.pem}"
KID="$(openssl pkey -in "$KEY" -pubout -outform DER | tail -c 32 | sha256sum | cut -c1-16)"
[ -f "keys/$KID.pub.pem" ] || { echo "the public key $KID is not in keys/" >&2; exit 1; }
if [ "$MODE" = --publish ]; then
  [ -z "$(git status --porcelain)" ] || { echo "the working tree has changes" >&2; exit 1; }
  git fetch -q origin main; [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "main is not origin/main" >&2; exit 1; }
  OUT=dist; HIST=history
else
  OUT="$(mktemp -d /tmp/republish.XXXXXX)"; mkdir -p "$OUT/history"; cp history/* "$OUT/history/"; HIST="$OUT/history"
fi
python3 scripts/catalogue.py check
python3 scripts/catalogue.py build --out "$OUT" --history "$HIST" --key-id "$KID"
scripts/sign.sh "$OUT/catalogue.json"
python3 scripts/catalogue.py verify "$OUT/catalogue.json" "$OUT/catalogue.json.sig" --keys keys --downloads
SEQ="$(jq .sequence "$OUT/catalogue.json")"; echo "sequence $SEQ, expires $(jq -r .expires "$OUT/catalogue.json")"
[ "$MODE" = --publish ] || { echo "dry run ok: $OUT"; exit 0; }
cp "$OUT/catalogue.json" "history/catalogue-$SEQ.json"; cp "$OUT/catalogue.json.sig" "history/catalogue-$SEQ.json.sig"
gh release upload catalogue "$OUT/catalogue.json" "$OUT/catalogue.json.sig" --repo modcron/marketplace --clobber
git add history && git commit -q -m "Catalogue sequence $SEQ" && git push -q origin main
# from outside, with no login (a new upload can take a little while to answer)
BASE=https://github.com/modcron/marketplace/releases/download/catalogue
T="$(mktemp -d)"; ok=0
for i in 1 2 3 4 5 6; do
  if curl -fsSL "$BASE/catalogue.json" -o "$T/catalogue.json" && curl -fsSL "$BASE/catalogue.json.sig" -o "$T/catalogue.json.sig" \
     && [ "$(jq .sequence "$T/catalogue.json")" = "$SEQ" ]; then ok=1; break; fi; sleep 20; done
[ "$ok" = 1 ] || { echo "the published catalogue does not answer with sequence $SEQ" >&2; exit 1; }
python3 scripts/catalogue.py verify "$T/catalogue.json" "$T/catalogue.json.sig" --keys keys
echo "published and verified from outside: sequence $SEQ"
