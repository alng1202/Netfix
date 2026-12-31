#!/bin/zsh
# Installs the `netfix` command (/usr/local/bin/netfix) for a Netfix.app that's already on this Mac.
# The installer (build-pkg.sh) does this by itself; use this for a copy you built or dragged in.
#   ./macOS/scripts/install-cli.sh                      # /Applications/Netfix.app
#   ./macOS/scripts/install-cli.sh build/Netfix.app     # the one build-app.sh made
# Also installs password-free Wi‑Fi diagnostics for "Create a diagnostic report" (macOS/scripts/installer/install-wifi-diagnostics).
# Needs your password (sudo): /usr/local/bin belongs to the system.
set -euo pipefail
cd "$(dirname "$0")/../.."
APP="${1:-/Applications/Netfix.app}"
APP="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
[[ -x "$APP/Contents/MacOS/Netfix" ]] || { echo "No Netfix app at $APP"; exit 1; }
TMP="$(mktemp -t netfix-command)"
sed "s|/Applications/Netfix.app|$APP|" macOS/scripts/installer/netfix-command > "$TMP"
sudo mkdir -p /usr/local/bin
sudo install -m 755 "$TMP" /usr/local/bin/netfix
rm -f "$TMP"
sudo sh macOS/scripts/installer/install-wifi-diagnostics macOS/scripts/installer
echo "Installed /usr/local/bin/netfix → $APP"
echo "Installed password-free Wi‑Fi diagnostics (/etc/sudoers.d/netfix)"
echo "Try: netfix --help"
