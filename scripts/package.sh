#!/bin/sh
# Build dist/amux-VERSION-macos-ARCH.tar.gz: the amux executable, its README and license.
# zmx is not included: brew install neurosnap/tap/zmx
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:-"$ROOT/dist"}
cd "$ROOT"
swift build -c release --product amux
VERSION=$(AMUX_SUPPORT_DIR=/nonexistent .build/release/amux version | sed -n 's/^amux //p')
NAME="amux-$VERSION-macos-$(uname -m)"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT HUP INT TERM
mkdir "$STAGE/$NAME"
install -m 755 .build/release/amux "$STAGE/$NAME/amux"
strip "$STAGE/$NAME/amux" # Symbols only: about 40% smaller. Signed after, as stripping invalidates the signature.
codesign --force --sign - "$STAGE/$NAME/amux" 2>/dev/null # Ad hoc: private use, not Developer ID.
cp README.md LICENSE "$STAGE/$NAME/"
mkdir -p "$OUT"
tar -C "$STAGE" -czf "$OUT/$NAME.tar.gz" "$NAME"
printf 'Built %s\n' "$OUT/$NAME.tar.gz"
shasum -a 256 "$OUT/$NAME.tar.gz"
