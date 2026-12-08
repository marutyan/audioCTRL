#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="AudioCTRL"
APP_BUNDLE="${ROOT_DIR}/dist/${APP_NAME}.app"
SCRATCH_PATH="${SCRATCH_PATH:-${ROOT_DIR}/.build}"
# Swift 6.4.2 の release 最適化パスでコンパイラがクラッシュする現象を回避するため -Onone を指定する
EXTRA_FLAGS=(-Xswiftc -Onone)
if [[ -n "${SWIFT_DISABLE_SANDBOX:-}" ]]; then
    EXTRA_FLAGS+=(--disable-sandbox)
fi

echo "==> Building ${APP_NAME} (release)..."
swift build -c release --package-path "${ROOT_DIR}" --scratch-path "${SCRATCH_PATH}" "${EXTRA_FLAGS[@]}"

BIN_PATH="$(swift build -c release --package-path "${ROOT_DIR}" --scratch-path "${SCRATCH_PATH}" "${EXTRA_FLAGS[@]}" --show-bin-path)"
EXECUTABLE="${BIN_PATH}/AudioCTRLApp"

if [[ ! -f "${EXECUTABLE}" ]]; then
    echo "Error: Executable not found at ${EXECUTABLE}" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "${EXECUTABLE}" "${APP_BUNDLE}/Contents/MacOS/AudioCTRLApp"
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"

SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}')}"
if [[ -n "${SIGN_IDENTITY}" ]]; then
    echo "==> Codesigning ${APP_BUNDLE} with '${SIGN_IDENTITY}'..."
    codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
else
    echo "==> Ad-hoc codesigning ${APP_BUNDLE}..."
    codesign --force --deep --sign - "${APP_BUNDLE}"
fi

echo "==> Done: ${APP_BUNDLE}"
