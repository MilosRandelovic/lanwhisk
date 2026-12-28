#!/usr/bin/env bash

# Build, sign and notarize LanWhisk.app, then update the Homebrew cask's version and checksum.
# Run by the release workflow on a push to main; also runnable locally.
#
# The app is signed with a "Developer ID Application" certificate and the hardened runtime, carries a
# Developer ID provisioning profile that authorizes topology observation, and is notarized and stapled.
# Without the profile or the certificate it stops before building anything.
#
# Environment:
#   SHORT_VERSION         the version to build (default: the latest version tag, or 0.0.0 when there is none)
#   PROVISIONING_PROFILE  the Developer ID provisioning profile to embed (required); a relative path is
#                         read from the repository root
#   SIGN_IDENTITY         signing identity to use instead of the first Developer ID found
#   NOTARY_PROFILE        stored notarytool credential profile (default: LanWhisk-notary)
#   NOTARY_APPLE_ID, NOTARY_TEAM_ID, NOTARY_PASSWORD
#                         notary credentials, used instead of a stored profile
#   TAP_CASK              cask file to update (default: ../homebrew-lanwhisk/Casks/lanwhisk.rb)

set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/common.sh

NOTARY_PROFILE="${NOTARY_PROFILE:-LanWhisk-notary}"
: "${PROVISIONING_PROFILE:?Set PROVISIONING_PROFILE to the Developer ID provisioning profile to embed}"
if [ ! -f "$PROVISIONING_PROFILE" ]; then
  echo "ERROR: No provisioning profile at $PROVISIONING_PROFILE" >&2
  exit 1
fi
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
  echo "ERROR: No Developer ID Application certificate found. A release is always signed and notarized." >&2
  exit 1
fi

assemble_bundle

WORK="$(mktemp -d "${TMPDIR:-/tmp}/lanwhisk-release.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# A restricted entitlement is honoured only when the signature also names the application and team the
# profile was issued for. Xcode adds those two to a build it signs; here they are read from the profile.
echo "==> Embedding provisioning profile"
cp "$PROVISIONING_PROFILE" "$APP/Contents/embedded.provisionprofile"
security cms -D -i "$PROVISIONING_PROFILE" > "$WORK/profile.plist"
TEAM="$(plutil -extract TeamIdentifier.0 raw -o - "$WORK/profile.plist")"
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$APP/Contents/Info.plist")"
cp Resources/LanWhisk.entitlements "$WORK/release.entitlements"
/usr/libexec/PlistBuddy \
  -c "Add :com.apple.application-identifier string $TEAM.$BUNDLE_ID" \
  -c "Add :com.apple.developer.team-identifier string $TEAM" \
  "$WORK/release.entitlements" >/dev/null

echo "==> Code-signing (Developer ID, hardened runtime)"
codesign --force --options runtime --timestamp --sign "$IDENTITY" --entitlements "$WORK/release.entitlements" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
# The identifiers above come from the profile, so they say nothing about the certificate that signed. A certificate
# of another team passes every check here and is refused on the Macs the release is installed on.
# A description that cannot be read leaves the team empty, which the comparison below reports.
SIGNED_TEAM="$(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p' || true)"
if [ "$SIGNED_TEAM" != "$TEAM" ]; then
  echo "ERROR: Signed by team ${SIGNED_TEAM:-(none)}, but the provisioning profile belongs to team $TEAM" >&2
  exit 1
fi
swift run -c release lanwhisk-tool verify-release "$APP"

ZIP="$APP_NAME.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> Submitting to Apple notary service"
if [ -n "${NOTARY_APPLE_ID:-}" ]; then
  xcrun notarytool submit "$ZIP" --apple-id "$NOTARY_APPLE_ID" \
    --team-id "$NOTARY_TEAM_ID" --password "$NOTARY_PASSWORD" --wait
else
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
fi
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
# The archive people download is made after stapling, so it carries the ticket.
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
CASK="${TAP_CASK:-../homebrew-lanwhisk/Casks/lanwhisk.rb}"
if [ -f "$CASK" ]; then
  /usr/bin/sed -i '' -E "s/^  version \".*\"/  version \"$SHORT_VERSION\"/" "$CASK"
  /usr/bin/sed -i '' -E "s/^  sha256 \".*\"/  sha256 \"$SHA\"/" "$CASK"
  echo "==> Updated $CASK"
fi

echo "==> Release artifact: $(pwd)/$ZIP"
echo "    version: $SHORT_VERSION"
echo "    sha256:  $SHA"
