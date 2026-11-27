#!/bin/sh
# Reports the current terminal; --viewer NAME --expect BUNDLE checks an installed
# viewer. --activate additionally checks foreground activation of that application.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM
swiftc -parse-as-library -emit-module -emit-library -module-name AmuxProtocol \
  "$ROOT"/Sources/AmuxProtocol/*.swift -emit-module-path "$TEST_DIR/AmuxProtocol.swiftmodule" -o "$TEST_DIR/libAmuxProtocol.dylib"
swiftc -parse-as-library -I "$TEST_DIR" -L "$TEST_DIR" -lAmuxProtocol -Xlinker -rpath -Xlinker "$TEST_DIR" \
  "$ROOT/Sources/AmuxTerminal/TerminalIntegration.swift" "$ROOT/Tests/Interactive/TerminalIntegrationProbe.swift" -o "$TEST_DIR/AMUX-terminal-test"
"$TEST_DIR/AMUX-terminal-test" "$@"
