#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIGURATION="${CONFIGURATION:-release}"
BUILD_DIR="${MACOS_DIR}/build"
APP_DIR="${BUILD_DIR}/Dolmetscher.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_CONTENTS_DIR="${CONTENTS_DIR}/MacOS"

cd "${MACOS_DIR}"

echo "Building Dolmetscher (${CONFIGURATION}) with SwiftPM..."
swift build -c "${CONFIGURATION}" --product Dolmetscher

BIN_DIR="$(swift build -c "${CONFIGURATION}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/Dolmetscher"
if [[ ! -x "${BIN_PATH}" ]]; then
    echo "error: expected executable at ${BIN_PATH}" >&2
    exit 1
fi

rm -rf "${APP_DIR}"
mkdir -p "${MACOS_CONTENTS_DIR}" "${CONTENTS_DIR}/Resources"

cp "${BIN_PATH}" "${MACOS_CONTENTS_DIR}/Dolmetscher"
cp "${MACOS_DIR}/Info.plist" "${CONTENTS_DIR}/Info.plist"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

# Ad-hoc sign the local bundle so macOS can identify it for TCC prompts.
codesign --force --sign - --timestamp=none --entitlements "${MACOS_DIR}/Dolmetscher.entitlements" "${APP_DIR}" >/dev/null

echo "Built ${APP_DIR}"
echo "Run: open \"${APP_DIR}\""
