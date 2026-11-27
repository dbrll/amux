#!/bin/sh
# All automated tests. None touches the installed host, launchd or real sessions.
#   scripts/test.sh                 unit tests, AppKit interaction tests, agent integrations
#   scripts/test.sh --integration   also isolated end-to-end tests: real zmx and temporary host,
#                                   and sidebar launch (shows a window briefly); needs zmx in the PATH
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

INTEGRATION=false
[ "${1:-}" = --integration ] && INTEGRATION=true
set --
if [ "$(xcode-select -p)" = /Library/Developer/CommandLineTools ]; then
  # Command Line Tools builds intermittently omit swift-testing's macro plugin; name it explicitly.
  PLUGINS=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
  [ -d "$PLUGINS" ] && set -- -Xswiftc -plugin-path -Xswiftc "$PLUGINS"
fi

swift test "$@"
node --experimental-strip-types Tests/Integration/test_pi_extension.mjs
if $INTEGRATION; then
  swift build -c release
  python3 Tests/Integration/test_job_control.py
  python3 Tests/Integration/test_restore.py
  python3 Tests/Integration/test_sidebar_launch.py
  python3 Tests/Integration/test_remote.py
  python3 Tests/Integration/test_opencode.py
  python3 Tests/Integration/test_codex.py
fi
"$ROOT/scripts/test-interactive.sh"
