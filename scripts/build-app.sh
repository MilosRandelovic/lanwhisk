#!/usr/bin/env bash

# Build LanWhisk.app for local use, ad-hoc signed. No Apple Developer account required.
# An ad-hoc signature cannot carry the topology entitlement; for that, see build-signed-app.sh.

set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/common.sh

assemble_bundle

echo "==> Code-signing (ad-hoc)"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"

echo "==> Done: $APP"
echo "    Launch it:   open \"$APP\""
