#!/bin/bash
# Builds "VPN Pause.app" into ./build. Needs Xcode Command Line Tools (xcode-select --install).
# ./build.sh            build only
# ./build.sh install    build, copy to /Applications and open it
set -euo pipefail
cd "$(dirname "$0")"

APP="build/VPN Pause.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp app/Info.plist "$APP/Contents/Info.plist"

swiftc -O -target arm64-apple-macos12 -o build/VPNPause-arm64 app/main.swift
swiftc -O -target x86_64-apple-macos12 -o build/VPNPause-x86_64 app/main.swift
lipo -create build/VPNPause-arm64 build/VPNPause-x86_64 -output "$APP/Contents/MacOS/VPNPause"
rm build/VPNPause-arm64 build/VPNPause-x86_64

codesign --force --sign - "$APP"
echo "Built $APP"

if [ "${1:-}" = install ]; then
  pkill -x VPNPause 2>/dev/null && sleep 1 || true
  rm -rf "/Applications/VPN Pause.app"
  cp -R "$APP" /Applications/
  open "/Applications/VPN Pause.app"
  echo "Installed to /Applications and started. Look for the shield in the menu bar."
fi
