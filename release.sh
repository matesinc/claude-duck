#!/bin/bash
# Releases a new Claude Duck as a GitHub release. Installed copies pick it up by themselves within
# 4 hours, silently.
# Usage: ./release.sh 0.2.0 "What changed"
#
# Needs, on this Mac: the "MATES Claude Duck Signing" certificate in the keychain (installed copies
# refuse anything else), and gh signed in with write access to matesinc/claude-duck.
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${1:?usage: ./release.sh 0.2.0 \"What changed\"}"
NOTES="${2:?usage: ./release.sh 0.2.0 \"What changed\"}"
REPO=matesinc/claude-duck
security find-identity -p codesigning | grep -q "MATES Claude Duck Signing" \
  || { echo "The MATES Claude Duck Signing certificate is not in this Mac's keychain."; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "Commit your changes first."; exit 1; }

# The build number always goes up: one more than the newest release's.
TMP="$(mktemp -d)"
LAST=0
if gh release download --repo "$REPO" --pattern latest.json --dir "$TMP" 2>/dev/null; then
  LAST=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['build'])" "$TMP/latest.json")
fi
BUILD=$((LAST + 1))

VERSION="$VERSION" BUILD="$BUILD" ./build.sh
python3 - "$VERSION" "$BUILD" "$NOTES" <<'PY'
import hashlib, json, sys, datetime
version, build, notes = sys.argv[1], int(sys.argv[2]), sys.argv[3]
data = open("build/ClaudeDuck.zip", "rb").read()
json.dump({"version": version, "build": build, "sha256": hashlib.sha256(data).hexdigest(), "size": len(data),
           "url": f"https://github.com/matesinc/claude-duck/releases/download/v{version}/ClaudeDuck.zip",
           "notes": notes,
           "publishedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")},
          open("build/latest.json", "w"), indent=2)
PY
cp install.sh build/install.sh
git push -q origin HEAD
gh release create "v$VERSION" --repo "$REPO" --target "$(git rev-parse HEAD)" --title "Claude Duck $VERSION" \
  --notes "$NOTES" build/ClaudeDuck.zip build/latest.json build/install.sh
echo "Released Claude Duck $VERSION (build $BUILD). Installed copies update within 4 hours."
