#!/bin/zsh
# Builds the Netfix installer, build/Netfix-Installer.pkg: people pick where Netfix goes (Applications on this Mac
# by default, or a USB drive) and it installs. Also builds "Netfix USB Kit". Builds the app first.
set -euo pipefail
cd "$(dirname "$0")/../.."
./macOS/scripts/build-app.sh
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" build/Netfix.app/Contents/Info.plist)
SRC=macOS/scripts/installer
WORK=build/pkg
rm -rf "$WORK" && mkdir -p "$WORK/root/Applications" "$WORK/scripts-app"
ditto build/Netfix.app "$WORK/root/Applications/Netfix.app"

cp "$SRC/scripts-app/postinstall" "$WORK/scripts-app/"
# The `netfix` command, which postinstall puts in /usr/local/bin when Netfix goes on this Mac.
cp "$SRC/netfix-command" "$WORK/scripts-app/"
# Password-free Wi‑Fi diagnostics for the diagnostic report: postinstall installs the script and its sudoers rule.
cp "$SRC/install-wifi-diagnostics" "$SRC/wifi-diagnostics" "$SRC/netfix-sudoers" "$WORK/scripts-app/"

# Install exactly where the user chose: no "relocating" onto another copy of Netfix found elsewhere.
pkgbuild --analyze --root "$WORK/root" "$WORK/component.plist" >/dev/null
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$WORK/component.plist"
pkgbuild --root "$WORK/root" --component-plist "$WORK/component.plist" --identifier com.netfix.Netfix.app \
  --version "$VERSION" --install-location / --scripts "$WORK/scripts-app" "$WORK/app.pkg" >/dev/null

# The USB kit: Netfix plus "Make Netfix USB" (erases a USB drive after you type ERASE, then puts Netfix on it).
KIT="build/Netfix USB Kit"
rm -rf "$KIT" && mkdir -p "$KIT"
ditto build/Netfix.app "$KIT/Netfix.app"
cp "$SRC/Make Netfix USB.command" "$KIT/"

sed "s/VERSION/$VERSION/g" "$SRC/Distribution.xml" > "$WORK/Distribution.xml"
OUT=build/Netfix-Installer.pkg
productbuild --distribution "$WORK/Distribution.xml" --resources "$SRC/resources" --package-path "$WORK" "$OUT.unsigned" >/dev/null
# Signing an installer needs an Apple "Developer ID Installer" certificate; without one it's left unsigned
# (macOS then asks people to confirm it: right-click, Open).
if security find-identity -v | grep -q "Developer ID Installer"; then
  productsign --sign "Developer ID Installer" "$OUT.unsigned" "$OUT" >/dev/null && rm "$OUT.unsigned"
  echo "Built $OUT (signed)"
else
  mv "$OUT.unsigned" "$OUT"
  echo "Built $OUT (unsigned: no Developer ID Installer certificate)"
fi
