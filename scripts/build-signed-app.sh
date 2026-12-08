#!/usr/bin/env bash

# Build LanWhisk.app with a provisioned development signature, which the topology entitlement needs.
# Requires Xcode, XcodeGen and DEVELOPMENT_TEAM; can contact Apple. Replaces the workspace app only
# after the candidate passes every check.

set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/common.sh
: "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to your Apple developer team ID}"
mkdir -p .build
swift scripts/make-icon.swift
xcodegen generate --spec project.yml
xcodebuild -project LanWhisk.xcodeproj -scheme LanWhiskDesktop -configuration Release \
  -derivedDataPath .build/signed -allowProvisioningUpdates -allowProvisioningDeviceRegistration "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM" \
  "MARKETING_VERSION=$SHORT_VERSION" "CURRENT_PROJECT_VERSION=$BUILD_VERSION" clean build
SOURCE_APP=".build/signed/Build/Products/Release/LanWhisk.app"
STAGING="$(mktemp -d "$PWD/.lanwhisk-build.XXXXXX")"
cleanup() {
  local result=$?
  if [ -e "$STAGING/previous.app" ] && [ ! -e "$PWD/LanWhisk.app" ]; then
    if ! mv "$STAGING/previous.app" "$PWD/LanWhisk.app"; then
      echo "Could not restore the previous build; it is retained at $STAGING/previous.app" >&2
      return 1
    fi
  fi
  rm -rf "$STAGING"
  return "$result"
}
trap cleanup EXIT
ditto "$SOURCE_APP" "$STAGING/candidate.app"
CANDIDATE="$STAGING/candidate.app"
test -f "$CANDIDATE/Contents/Resources/AppIcon.icns"
IDENTIFICATION_RESOURCES="$CANDIDATE/Contents/Resources/LanWhisk_LanWhiskCore.bundle/Contents/Resources"
for resource in vendors.json recog-mdns.xml Recog-LICENSE.txt Recog-SOURCE.txt; do
  if [ ! -f "$IDENTIFICATION_RESOURCES/$resource" ]; then
    echo "Missing identification resource: $resource" >&2
    exit 1
  fi
done
codesign --verify --deep --strict "$CANDIDATE"
swift run -c release lanwhisk-tool verify-signing "$CANDIDATE"
if [ -e "$PWD/LanWhisk.app" ]; then
  mv "$PWD/LanWhisk.app" "$STAGING/previous.app"
fi
mv "$CANDIDATE" "$PWD/LanWhisk.app"
echo "Built signed $PWD/LanWhisk.app"
