#!/usr/bin/env bash
# build.sh — Compile ListenerBar.app without Xcode.
# Output: ./ListenerBar.app — drag to /Applications, double-click to run.
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="ListenerBar"
APP_DIR="${APP_NAME}.app"
CONTENTS="${APP_DIR}/Contents"
MACOS="${CONTENTS}/MacOS"
RES="${CONTENTS}/Resources"

echo "==> Cleaning previous build..."
rm -rf "${APP_DIR}"
mkdir -p "${MACOS}" "${RES}"

echo "==> Compiling Swift sources..."
swiftc \
    -O \
    -target arm64-apple-macos14.0 \
    -framework SwiftUI \
    -framework AppKit \
    -framework Combine \
    -lsqlite3 \
    -o "${MACOS}/${APP_NAME}" \
    "${APP_NAME}/ListenerBarApp.swift" \
    "${APP_NAME}/ItemStore.swift" \
    "${APP_NAME}/PopoverView.swift"

echo "==> Copying Info.plist..."
cp "${APP_NAME}/Info.plist" "${CONTENTS}/Info.plist"

echo "==> Ad-hoc signing..."
codesign --force --deep --sign - "${APP_DIR}"

echo
echo "Built: ${APP_DIR}"
echo
echo "Run it now:        open ./${APP_DIR}"
echo "Install to /Apps:  cp -r ./${APP_DIR} /Applications/"
echo
echo "After first launch you'll see an ear icon in the menu bar."
