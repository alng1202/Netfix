#!/bin/zsh
# Runs the tests. With Command Line Tools only, SwiftPM sometimes fails to load Swift Testing's
# macro plugin ("plugin for module 'TestingMacros' not found"), so load it explicitly.
set -euo pipefail
cd "$(dirname "$0")/../.."
PLUGIN=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib
if [[ -f "$PLUGIN" ]]; then
  exec swift test -Xswiftc -load-plugin-library -Xswiftc "$PLUGIN" "$@"
fi
exec swift test "$@"
