#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Releases one plugin version into the catalogue.
#   scripts/release-plugin.sh <plugin-id> <version> --dry-run [--checkout DIR] [--tested-with LIST]
#   scripts/release-plugin.sh <plugin-id> <version> --publish [--checkout DIR] [--notes-file F] [--tested-with LIST]
# --dry-run: works in a scratch directory from a clone of origin/main (a SNAPSHOT pom version is replaced by <version> there), builds,
#   tests, checks the jar, makes the catalogue and signs it with the real key, all under /tmp: nothing is pushed, released or committed.
# --publish: only when the maintainer has decided to release this version. Runs from a clean main = origin/main whose pom has <version>; makes the GitHub
#   release <tag>, checks the downloaded asset's sha256, adds the version to plugins/<id>.json, builds and signs the catalogue,
#   uploads it to the `catalogue` release, and verifies it from the outside.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
fail() { printf '\n\033[31mrelease-plugin.sh: %s\033[0m\n' "$*" >&2; exit 1; }
ID="${1:-}"; VERSION="${2:-}"; shift 2 2>/dev/null || fail "usage: release-plugin.sh <plugin-id> <version> --dry-run|--publish"
MODE=""; CHECKOUT=""; NOTES_FILE=""; TESTED_WITH=""
while [ $# -gt 0 ]; do case "$1" in
  --dry-run) MODE=dry ;; --publish) MODE=publish ;;
  --checkout) shift; CHECKOUT="$1" ;; --notes-file) shift; NOTES_FILE="$1" ;; --tested-with) shift; TESTED_WITH="$1" ;;
  *) fail "unknown option $1" ;; esac; shift; done
[ -n "$MODE" ] || fail "say --dry-run or --publish"
for t in java mvn git unzip sha256sum openssl python3 jq; do command -v $t >/dev/null || fail "'$t' is missing"; done
ENTRY="$HERE/plugins/$ID.json"; [ -f "$ENTRY" ] || fail "no entry $ENTRY"
REPOSITORY="$(jq -r .repository "$ENTRY")"; REPO_NAME="${REPOSITORY#*/}"
KEY="${MODCRON_SIGNING_KEY:-$HOME/.modcron-signing/catalogue-ed25519.pem}"
KID="$(openssl pkey -in "$KEY" -pubout -outform DER | tail -c 32 | sha256sum | cut -c1-16)"
[ -f "$HERE/keys/$KID.pub.pem" ] || fail "the public key $KID is not in keys/"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,3}(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] || fail "'$VERSION' is not a version servers understand"
CHECKOUT="${CHECKOUT:-$HOME/$REPO_NAME}"
SCRATCH="$(mktemp -d /tmp/release-$ID.XXXXXX)"

# 1. the source
if [ "$MODE" = dry ]; then
  say "Scratch clone of origin/main of $REPOSITORY"
  git -C "$CHECKOUT" fetch -q origin main
  git clone -q "$CHECKOUT" "$SCRATCH/src" && git -C "$SCRATCH/src" checkout -q "$(git -C "$CHECKOUT" rev-parse origin/main)"
  SRC="$SCRATCH/src"
  if grep -q -- '-SNAPSHOT</version>' "$SRC/pom.xml"; then
    # first <version> after the project's artifactId (the plugin's own), in the scratch copy only
    python3 - "$SRC/pom.xml" "$VERSION" <<'PY'
import re,sys
p,v=sys.argv[1:3]; s=open(p).read()
s2=re.sub(r'(<artifactId>[^<]+</artifactId>\s*<version>)[^<]*(</version>)',lambda m:m.group(1)+v+m.group(2),s,count=1)
assert s2!=s; open(p,'w').write(s2)
PY
  fi
else
  SRC="$CHECKOUT"
  [ -z "$(git -C "$SRC" status --porcelain)" ] || fail "$SRC has changes"
  [ "$(git -C "$SRC" rev-parse --abbrev-ref HEAD)" = main ] || fail "release from main"
  git -C "$SRC" fetch -q origin main; [ "$(git -C "$SRC" rev-parse HEAD)" = "$(git -C "$SRC" rev-parse origin/main)" ] || fail "main is not origin/main"
fi
COMMIT="$(git -C "$SRC" rev-parse HEAD)"; echo "source: $REPO_NAME at $COMMIT"

# 2. build with the tests
say "Build and test"
( cd "$SRC" && mvn -B -q clean verify ) || fail "the build or its tests failed"
mapfile -t JARS < <(ls "$SRC"/target/*.jar | grep -v -e '/original-' -e '-sources\.jar$' -e '-javadoc\.jar$' -e '-tests\.jar$')
[ "${#JARS[@]}" -eq 1 ] || fail "expected one plugin jar, found: ${JARS[*]:-none}"
JAR="${JARS[0]}"

# 3. checks on the jar: the descriptor, and what is inside
manifest() { unzip -p "$JAR" META-INF/MANIFEST.MF | tr -d '\r' | awk -v k="$1" '/^$/{exit} /^ /{if(cur==k)val=val substr($0,2);next} {cur=substr($0,1,index($0,":")-1); if(cur==k)val=substr($0,length(k)+3)} END{print val}'; }
say "Checking the jar"
[ "$(manifest Modcron-Plugin-Id)" = "$ID" ] || fail "jar id '$(manifest Modcron-Plugin-Id)' is not $ID"
[ "$(manifest Modcron-Plugin-Version)" = "$VERSION" ] || fail "jar version '$(manifest Modcron-Plugin-Version)' is not $VERSION"
[ "${REPOSITORY,,}" = "$(manifest Modcron-Plugin-Repository | tr A-Z a-z)" ] || fail "jar repository differs from the entry's $REPOSITORY"
NODE_API_FULL="$(unzip -p "$JAR" META-INF/modcron/node-api-version 2>/dev/null | tr -d '\r\n ' || true)"   # newer jars (Node API 0.4+)
[ -n "$NODE_API_FULL" ] || NODE_API_FULL="$(manifest Modcron-Node-API-Version)"   # older jars
NODE_API="$(echo "$NODE_API_FULL" | grep -oE '^[0-9]+\.[0-9]+')"
NATIVE="$(manifest Modcron-Plugin-Native-Access | tr '[:upper:]' '[:lower:]' | tr -d ' ')"   # true, false or empty
case "$NATIVE" in true) NATIVE_FLAG=(--native-access) ;; false|"") NATIVE_FLAG=() ;; *) fail "Modcron-Plugin-Native-Access must be true or false, not '$NATIVE'." ;; esac
[ -n "$NODE_API" ] || fail "no Node API version in the jar"
OUTSIDE="$(unzip -Z1 "$JAR" | grep -v -E '/$|^com/modcron/|^META-INF/' || true)"
[ -z "$OUTSIDE" ] || echo "NOTE: entries outside com/modcron and META-INF (bundled libraries? their licences must be in NOTICE):"$'\n'"$(echo "$OUTSIDE" | head -5)"
unzip -Z1 "$JAR" | grep -q '^com/modcron/engine/' && fail "the jar bundles the engine"
unzip -Z1 "$JAR" | grep -q -E '^(META-INF/)?(LICENSE|NOTICE)' || echo "NOTE: the jar has no LICENSE/NOTICE file yet (a plugin should carry its licence)"
SIZE="$(stat -c %s "$JAR")"
[ "$SIZE" -lt $((50*1024*1024)) ] || fail "jar is $SIZE bytes: not under the server's default download limit of 50 MB"
[ "$SIZE" -le $((40*1024*1024)) ] || echo "WARNING: jar is $((SIZE/1024/1024)) MB; the server's default download limit is 50 MB"
SHA="$(sha256sum "$JAR" | cut -d' ' -f1)"
echo "jar $(basename "$JAR"): $SIZE bytes, sha256 $SHA, Node API $NODE_API_FULL"

TAG="v$VERSION"; ASSET="$ID-$VERSION.jar"
if [ "$MODE" = dry ]; then
  say "Dry run: catalogue in $SCRATCH"
  mkdir -p "$SCRATCH/plugins" "$SCRATCH/dist" "$SCRATCH/history" "$SCRATCH/assets"
  cp "$HERE"/plugins/*.json "$SCRATCH/plugins/"; cp "$JAR" "$SCRATCH/assets/$ASSET"
  python3 "$HERE/scripts/catalogue.py" add-version "$ID" "$VERSION" --entries "$SCRATCH/plugins" --tag "$TAG" \
    --url "file://$SCRATCH/assets/$ASSET" --sha256 "$SHA" --size "$SIZE" --node-api "$NODE_API" --types-json "${TYPES_JSON:?TYPES_JSON: file with the type lists read from the jar}" --tested-with "$TESTED_WITH" \
    --notes "dry run" ${NATIVE_FLAG[@]+"${NATIVE_FLAG[@]}"}
  python3 "$HERE/scripts/catalogue.py" build --entries "$SCRATCH/plugins" --history "$SCRATCH/history" --out "$SCRATCH/dist" --key-id "$KID"
  "$HERE/scripts/sign.sh" "$SCRATCH/dist/catalogue.json"
  python3 "$HERE/scripts/catalogue.py" verify "$SCRATCH/dist/catalogue.json" "$SCRATCH/dist/catalogue.json.sig" --keys "$HERE/keys" --downloads
  echo; echo "Dry run done: nothing pushed, released or committed. Files: $SCRATCH"
  exit 0
fi

# ---- publish
# single-plugin repos tag v<version>; a family repo will tag <id>/v<version> (not built yet)
[ "$(git -C "$SRC" ls-remote --tags origin "refs/tags/$TAG" | wc -l)" = 0 ] || fail "tag $TAG exists"
PRE=(); [[ "$VERSION" == *-* ]] && PRE=(--prerelease)
NOTES=(--generate-notes); [ -n "$NOTES_FILE" ] && NOTES=(--notes-file "$NOTES_FILE")
say "GitHub release $TAG on $REPOSITORY"
cp "$JAR" "$SCRATCH/$ASSET"; echo "$SHA  $ASSET" > "$SCRATCH/$ASSET.sha256"
gh release create "$TAG" "$SCRATCH/$ASSET" "$SCRATCH/$ASSET.sha256" --repo "$REPOSITORY" --target "$COMMIT" --title "$(manifest Modcron-Plugin-Name) $VERSION" "${NOTES[@]}" "${PRE[@]}"
URL="https://github.com/$REPOSITORY/releases/download/$TAG/$ASSET"
mkdir -p "$SCRATCH/back"; gh release download "$TAG" --repo "$REPOSITORY" --pattern "$ASSET" --dir "$SCRATCH/back"
[ "$(sha256sum "$SCRATCH/back/$ASSET" | cut -d' ' -f1)" = "$SHA" ] || fail "the downloaded asset differs from the built jar; the release exists, do not list it"
say "Catalogue"
python3 "$HERE/scripts/catalogue.py" add-version "$ID" "$VERSION" --tag "$TAG" --url "$URL" --sha256 "$SHA" --size "$SIZE" --node-api "$NODE_API" --types-json "${TYPES_JSON:?TYPES_JSON: file with the type lists read from the jar}" --tested-with "$TESTED_WITH" ${NATIVE_FLAG[@]+"${NATIVE_FLAG[@]}"}
( cd "$HERE" && python3 scripts/catalogue.py build --key-id "$KID" && scripts/sign.sh dist/catalogue.json )
SEQ="$(jq .sequence "$HERE/dist/catalogue.json")"
cp "$HERE/dist/catalogue.json" "$HERE/history/catalogue-$SEQ.json"; cp "$HERE/dist/catalogue.json.sig" "$HERE/history/catalogue-$SEQ.json.sig"
gh release view catalogue --repo modcron/marketplace >/dev/null 2>&1 || gh release create catalogue --repo modcron/marketplace --title "Catalogue" --notes "The signed plugin catalogue."
gh release upload catalogue "$HERE/dist/catalogue.json" "$HERE/dist/catalogue.json.sig" --repo modcron/marketplace --clobber
( cd "$HERE" && git add plugins history && git commit -q -m "$ID $VERSION: catalogue sequence $SEQ" && git push -q origin main )
python3 "$HERE/scripts/catalogue.py" verify "$HERE/dist/catalogue.json" "$HERE/dist/catalogue.json.sig" --downloads
echo "Released $ID $VERSION (catalogue sequence $SEQ)."
