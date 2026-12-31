#!/bin/zsh
# Builds Netfix.app into ./build using SwiftPM (works with Command Line Tools; no Xcode project needed).
set -euo pipefail
cd "$(dirname "$0")/../.."

CONFIG="${1:-release}"
# Universal binary: runs on Apple Silicon and Intel Macs.
ARCHS=(--arch arm64 --arch x86_64)
swift build -c "$CONFIG" "${ARCHS[@]}"
BIN="$(swift build -c "$CONFIG" "${ARCHS[@]}" --show-bin-path)/Netfix"

APP="build/Netfix.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Netfix"
# App icon (regenerate with: swift macOS/scripts/icon/make-icon.swift)
cp macOS/assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Netfix</string>
    <key>CFBundleDisplayName</key><string>Netfix</string>
    <key>CFBundleIdentifier</key><string>com.netfix.Netfix</string>
    <key>CFBundleExecutable</key><string>Netfix</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>NSBluetoothAlwaysUsageDescription</key><string>Netfix uses Bluetooth only when you click Turn Bluetooth on, Restart Bluetooth, or Connect your headphones.</string>
    <key>NSLocationUsageDescription</key><string>Netfix uses Location Services only to see your Wi‑Fi network's name, the access point you're connected to, and nearby networks, which macOS hides from apps without it. Netfix never looks up where you are.</string>
    <key>NSLocationWhenInUseUsageDescription</key><string>Netfix uses Location Services only to see your Wi‑Fi network's name, the access point you're connected to, and nearby networks, which macOS hides from apps without it. Netfix never looks up where you are.</string>
    <key>NSMicrophoneUsageDescription</key><string>Netfix listens to a microphone for 5 seconds when you click Test mic, to show whether it works. Nothing is recorded or saved.</string>
</dict>
</plist>
PLIST

# Sign with a fixed identity when there is one, so macOS remembers the permissions people give Netfix
# (Bluetooth, microphone, other apps' data) across rebuilds. Ad-hoc signing ("-") ties them to this exact
# build, so every rebuild asks again. NETFIX_SIGN_IDENTITY picks one; otherwise "Developer ID Application",
# then a local "Netfix Signing" certificate, then ad hoc.
IDENTITY="${NETFIX_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  for candidate in "Developer ID Application" "Netfix Signing"; do
    if security find-identity -v -p codesigning | grep -q "$candidate"; then IDENTITY="$candidate"; break; fi
  done
fi
if [[ -n "$IDENTITY" ]]; then
  # The hardened runtime (needed for Developer ID) blocks the microphone and Location Services (macOS then never
  # shows its question) unless the app says it uses them.
  ENTITLEMENTS="$(mktemp -t netfix-entitlements).plist"
  cat > "$ENTITLEMENTS" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.device.audio-input</key><true/><key>com.apple.security.personal-information.location</key><true/></dict></plist>
ENT
  codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" "$APP" >/dev/null
  rm -f "$ENTITLEMENTS"
  echo "Built $APP (signed: $IDENTITY)"
else
  codesign --force --sign - "$APP" >/dev/null
  echo "Built $APP (ad-hoc signed: macOS asks for permissions again after each rebuild)"
fi
