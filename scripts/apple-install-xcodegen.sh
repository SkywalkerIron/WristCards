#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version="2.49.1"
tool_dir="$repo_root/.build/tools/xcodegen-$version/bin"
binary="$tool_dir/xcodegen"

if [[ -x "$binary" ]] && [[ "$("$binary" --version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+')" == "$version" ]]; then
  exit 0
fi

source_dir="$(mktemp -d "${TMPDIR:-/tmp}/xcodegen-$version.XXXXXX")"
trap 'rm -rf "$source_dir"' EXIT

git clone --depth 1 --single-branch --branch "$version" \
  https://github.com/yonaskolb/XcodeGen.git "$source_dir/source"
test "$(git -C "$source_dir/source" rev-parse HEAD)" = 9a5e725b6f576216344d5d8f90e3ecab26672501
swift build --package-path "$source_dir/source" --configuration release --product xcodegen

mkdir -p "$tool_dir"
install -m 0755 "$source_dir/source/.build/release/xcodegen" "$binary"
actual_version="$("$binary" --version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+')"
if [[ "$actual_version" != "$version" ]]; then
  echo "Expected XcodeGen $version, got $actual_version" >&2
  exit 1
fi
echo "Installed XcodeGen $actual_version from the matching GitHub tag."
