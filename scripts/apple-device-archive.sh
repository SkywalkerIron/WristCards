#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
export PATH="$repo_root/.build/tools/xcodegen-2.49.1/bin:$PATH"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "xcodegen is required (2.49.1 or newer)." >&2
  exit 2
fi

xcodegen generate --spec project.yml
mkdir -p .build/apple
xcodebuild \
  -project WristCards.xcodeproj \
  -scheme WristCards \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath .build/apple/WristCards.xcarchive \
  CODE_SIGNING_ALLOWED=NO archive 2>&1 | tee .build/apple/device-archive.log
