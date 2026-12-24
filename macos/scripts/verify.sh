#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPORT_DIR="${MACOS_DIR}/build/reports"
APP_BINARY="${MACOS_DIR}/build/Dolmetscher.app/Contents/MacOS/Dolmetscher"

cd "${MACOS_DIR}"
mkdir -p "${REPORT_DIR}"

echo "==> swift test"
swift test

echo "==> build app bundle"
./scripts/build-app.sh

echo "==> self-test"
"${APP_BINARY}" --self-test "${REPORT_DIR}/selftest.txt"
cat "${REPORT_DIR}/selftest.txt"

echo "==> smoke check"
"${APP_BINARY}" --smoke-check "${REPORT_DIR}/smoke.txt"
cat "${REPORT_DIR}/smoke.txt"

echo "==> verification complete"
