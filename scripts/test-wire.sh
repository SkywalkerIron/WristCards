#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
export TZ=Asia/Shanghai
export WRIST_WIRE_LAB="$temp/exchange"
python backend/wire_check.py prepare "$WRIST_WIRE_LAB"
swift test
python backend/wire_check.py verify "$WRIST_WIRE_LAB"
