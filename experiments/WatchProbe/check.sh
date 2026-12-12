#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
xcodegen generate
for platform in 'watchOS Simulator' watchOS; do
  xcodebuild -scheme WristProbe -project WristProbe.xcodeproj -derivedDataPath build \
    -configuration Release -destination "generic/platform=$platform" CODE_SIGNING_ALLOWED=NO build
done
exe=build/Build/Products/Release-watchos/WristProbe.app/WristProbe
lipo -archs "$exe"
lipo "$exe" -verify_arch arm64_32 arm64
