#!/bin/bash
# Build VisorVM.app: the SwiftUI app plus the `visorvm` command-line tool, signed
# with the Virtualization entitlement. Signs ad hoc unless VISORVM_SIGN_IDENTITY is set.
#
#   scripts/build-app.sh [debug|release]   → build/VisorVM.app
set -euo pipefail

configuration="${1:-release}"
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

swift build -c "$configuration" --product VisorVMApp
swift build -c "$configuration" --product visorvm
bin="$(swift build -c "$configuration" --show-bin-path)"

app="$root/build/VisorVM.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$bin/VisorVMApp" "$app/Contents/MacOS/VisorVM"
# Not next to VisorVM in MacOS: on a case-insensitive disk "visorvm" would replace "VisorVM".
cp "$bin/visorvm" "$app/Contents/Helpers/visorvm"
cp Sources/VisorVMKit/Resources/windows-iso.sh Sources/VisorVMKit/Resources/hivex-setval.c "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/"

version="$(sed -nE 's/.*current = "(.*)".*/\1/p' Sources/VisorVMKit/Version.swift)"
build="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>VisorVM</string>
  <key>CFBundleDisplayName</key><string>VisorVM</string>
  <key>CFBundleIdentifier</key><string>io.github.atresnjo.VisorVM</string>
  <key>CFBundleExecutable</key><string>VisorVM</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>VMs can use your microphone when you allow it in their settings.</string>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict>
</plist>
PLIST

entitlements="$root/scripts/VisorVM.entitlements"
identity="${VISORVM_SIGN_IDENTITY:--}"
codesign --force --options runtime --entitlements "$entitlements" --sign "$identity" "$app/Contents/Helpers/visorvm"
codesign --force --options runtime --entitlements "$entitlements" --sign "$identity" "$app"
codesign --verify --strict "$app"
echo "$app"
