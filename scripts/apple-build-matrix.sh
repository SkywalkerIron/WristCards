#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
export PATH="$repo_root/.build/tools/xcodegen-2.49.1/bin:$PATH"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "XcodeGen 2.49.1 is required; run scripts/apple-install-xcodegen.sh first." >&2
  exit 2
fi
if [[ "$(xcodegen --version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+')" != "2.49.1" ]]; then
  echo "Expected XcodeGen 2.49.1, got $(xcodegen --version)." >&2
  exit 2
fi

xcodegen generate --spec project.yml
build_dir="$repo_root/.build/apple"
mkdir -p "$build_dir"

xcodebuild \
  -project WristCards.xcodeproj \
  -scheme WristCards \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$build_dir/ios-simulator" \
  CODE_SIGNING_ALLOWED=NO build 2>&1 | tee "$build_dir/ios-simulator.log"

xcodebuild \
  -project WristCards.xcodeproj \
  -scheme 'WristCards Watch App' \
  -configuration Debug \
  -destination 'generic/platform=watchOS Simulator' \
  -derivedDataPath "$build_dir/watch-simulator" \
  CODE_SIGNING_ALLOWED=NO build 2>&1 | tee "$build_dir/watch-simulator.log"

xcodebuild \
  -project WristCards.xcodeproj \
  -scheme WristCards \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$build_dir/ios-device" \
  CODE_SIGNING_ALLOWED=NO build 2>&1 | tee "$build_dir/ios-device.log"

xcodebuild \
  -project WristCards.xcodeproj \
  -scheme 'WristCards Watch App' \
  -configuration Release \
  -destination 'generic/platform=watchOS' \
  -derivedDataPath "$build_dir/watch-device" \
  CODE_SIGNING_ALLOWED=NO build 2>&1 | tee "$build_dir/watch-device.log"

ios_app="$build_dir/ios-device/Build/Products/Release-iphoneos/WristCards.app"
watch_app="$build_dir/watch-device/Build/Products/Release-watchos/WristCards Watch App.app"
ios_executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$ios_app/Info.plist")"
watch_executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$watch_app/Info.plist")"

echo "iOS device architectures: $(lipo -archs "$ios_app/$ios_executable")"
lipo "$ios_app/$ios_executable" -verify_arch arm64
echo "Watch device architectures: $(lipo -archs "$watch_app/$watch_executable")"
lipo "$watch_app/$watch_executable" -verify_arch arm64_32 arm64
for bundle in "$ios_app" "$watch_app" "$ios_app/Watch/WristCards Watch App.app"; do
  test -s "$bundle/Assets.car" || { echo "Missing compiled icon catalog in $bundle" >&2; exit 1; }
done
embedded="$ios_app/Watch/WristCards Watch App.app/Info.plist"
test -f "$embedded"
test "$(/usr/libexec/PlistBuddy -c 'Print :WKCompanionAppBundleIdentifier' "$embedded")" = "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ios_app/Info.plist")"
test "$(/usr/libexec/PlistBuddy -c 'Print :WKRunsIndependentlyOfCompanionApp' "$embedded")" = true

bash experiments/WatchProbe/check.sh
