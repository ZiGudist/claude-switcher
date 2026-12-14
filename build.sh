#!/bin/bash
# Builds Claude Switcher.app and installs it into /Applications.
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Claude Switcher.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS"
swiftc -O -target arm64-apple-macos14.0 main.swift -o "$APP/Contents/MacOS/ClaudeSwitcher"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
pkill -x ClaudeSwitcher 2>/dev/null || true
rm -rf "/Applications/Claude Switcher.app"
cp -R "$APP" /Applications/
open "/Applications/Claude Switcher.app"
