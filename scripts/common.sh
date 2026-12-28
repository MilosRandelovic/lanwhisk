#!/usr/bin/env bash

# The version values every build reads, and the bundle assembly of the ad-hoc and release builds.
# build-app.sh and release.sh call assemble_bundle. build-signed-app.sh takes only SHORT_VERSION and
# BUILD_VERSION and lets Xcode assemble its bundle from project.yml.
APP_NAME="LanWhisk"
BUILD_VERSION="1"
MIN_MACOS="14.0"
ICON_NAME="AppIcon"

# The version a build carries. release.yml passes the one it worked out from the pull requests' semver labels; any other
# build takes the latest version tag its checkout has, or 0.0.0 when it has none.
SHORT_VERSION="${SHORT_VERSION:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)}"
SHORT_VERSION="${SHORT_VERSION#v}"
SHORT_VERSION="${SHORT_VERSION:-0.0.0}"

# Copy the committed Info.plist to DESTINATION with the version written in. The committed file
# carries Xcode build-setting placeholders, which only the provisioned build's xcodebuild resolves.
write_info_plist() {
  local source="$1" destination="$2"
  cp "$source" "$destination"
  plutil -replace CFBundleShortVersionString -string "$SHORT_VERSION" "$destination"
  plutil -replace CFBundleVersion -string "$BUILD_VERSION" "$destination"
}

# Build the release binary and lay out <APP_NAME>.app (unsigned).
# Sets $APP to the bundle path for the caller.
assemble_bundle() {
  local root
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  cd "$root"

  echo "==> Building release"
  # SwiftPM passes the deployment target to the linker but not the SDK version, so ld stamps
  # LC_BUILD_VERSION's sdk field with the deployment target instead of the SDK actually used.
  # AppKit reads that stamp to pick a control's appearance, so without this a local build renders
  # system controls as macOS 14 would while an Xcode build renders them as its own SDK does.
  local sdk_version
  sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
  swift build -c release -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$sdk_version"
  local bin_dir
  bin_dir="$(swift build -c release --show-bin-path)"

  APP="$root/$APP_NAME.app"
  local contents="$APP/Contents"
  echo "==> Assembling $APP_NAME.app"
  rm -rf "$contents"
  mkdir -p "$contents/MacOS" "$contents/Resources"
  cp "$bin_dir/$APP_NAME" "$contents/MacOS/$APP_NAME"
  # Keep data bundles in Resources; MacOS is reserved for signed executable code.
  cp -R "$bin_dir/${APP_NAME}_LanWhiskCore.bundle" "$contents/Resources/"
  swift scripts/make-icon.swift
  cp "$root/.build/$ICON_NAME.icns" "$contents/Resources/$ICON_NAME.icns"

  write_info_plist "$root/Resources/Info.plist" "$contents/Info.plist"
}
