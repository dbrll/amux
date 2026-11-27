#!/bin/sh
# AppKit tests that need a real event loop or application termination, so they run
# as standalone programs rather than under `swift test`. No session is touched.
# Click tests need their window to become key: run them while not using another app.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
APP="$ROOT/Sources/AmuxSidebar"
TESTS="$ROOT/Tests/Interactive"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM

FAILED=""
run() {
  NAME=$1; shift
  swiftc -parse-as-library "$@" -o "$TEST_DIR/$NAME"
  "$TEST_DIR/$NAME" || FAILED="$FAILED $NAME"
}
run panel "$APP/PanelLifecycle.swift" "$TESTS/PanelLifecycleTests.swift"
run editing "$APP/SessionEditing.swift" "$TESTS/SessionEditingTests.swift"
run clicks "$APP/SessionEditing.swift" "$TESTS/SidebarClickTests.swift"
run menu "$APP/SidebarMenu.swift" "$TESTS/SidebarMenuTests.swift"
run context-menu "$APP/SessionEditing.swift" "$APP/SidebarMenu.swift" "$TESTS/SidebarContextMenuTests.swift"
if [ -n "$FAILED" ]; then
  printf 'FAILED:%s\n' "$FAILED" >&2
  exit 1
fi
