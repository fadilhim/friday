#!/usr/bin/env bash
# Manual release: universal build, Developer ID signature, notarization, zip and checksum.
# Publishes nothing; upload dist/*.zip yourself, then run scripts/homebrew-formula.sh.
#
#   CONFIRM=release VERSION=1.0.0 \
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" \
#   NOTARY_PROFILE=<xcrun notarytool store-credentials profile> scripts/release.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

: "${VERSION:?set VERSION, e.g. 1.0.0}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must be x.y.z" >&2; exit 2; }
: "${SIGN_IDENTITY:?set SIGN_IDENTITY to a Developer ID Application identity}"
: "${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile}"
[[ "${CONFIRM:-}" == "release" ]] || { echo "set CONFIRM=release to sign and notarize" >&2; exit 2; }
[[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]] || {
  echo "notarization needs a Developer ID Application identity" >&2
  exit 2
}
[[ -z "$(git status --porcelain)" ]] || { echo "working tree is not clean" >&2; exit 2; }

./scripts/check.sh
swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/friday"

mkdir -p dist
cp "$BIN" dist/friday
codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" dist/friday
codesign --verify --strict dist/friday

ZIP="dist/friday-$VERSION-macos-universal.zip"
rm -rf dist/package
mkdir dist/package
cp dist/friday dist/package/
# Only ship extension files from the checked commit, never ignored local files.
git archive HEAD extension | tar -xf - -C dist/package
# Until Apple accepts it, any exit removes the zip so it cannot be uploaded by mistake.
trap 'rm -f "$ZIP"' EXIT
ditto -c -k dist/package "$ZIP"
# A bare executable cannot be stapled; Gatekeeper checks the ticket online.
RESULT="$(xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait)" || {
  echo "$RESULT"
  echo "notarization submission failed" >&2
  exit 1
}
echo "$RESULT"
grep -q "status: Accepted" <<<"$RESULT" || { echo "notarization failed" >&2; exit 1; }
trap - EXIT
shasum -a 256 "$ZIP"
