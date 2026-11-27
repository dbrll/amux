#!/bin/sh
# Write Formula/amux.rb in a checkout of the Homebrew tap (github.com/dbrll/homebrew-tap) for the
# version in Sources/AmuxProtocol/Installation.swift. Its tag (vVERSION) must be pushed first.
#   scripts/update-formula.sh ../homebrew-tap
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TAP=${1:?usage: scripts/update-formula.sh TAP_CHECKOUT}
VERSION=$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' "$ROOT/Sources/AmuxProtocol/Installation.swift")
URL="https://github.com/dbrll/amux/archive/refs/tags/v$VERSION.tar.gz"
SHA=$(curl -fsSL "$URL" | shasum -a 256 | cut -d' ' -f1)
mkdir -p "$TAP/Formula"
cat > "$TAP/Formula/amux.rb" <<EOF
class Amux < Formula
  desc "No-nonsense agent multiplexer for macOS"
  homepage "https://github.com/dbrll/amux"
  url "$URL"
  sha256 "$SHA"
  license "MIT"

  depends_on macos: :ventura
  depends_on "neurosnap/tap/zmx"

  # Swift 6, from Xcode or the Command Line Tools.
  def install
    system "swift", "build", "--disable-sandbox", "-c", "release", "--product", "amux"
    bin.install ".build/release/amux"
  end

  def caveats
    <<~EOS
      Run amux in a terminal tab: it sets up its background service on first launch.
      Before brew uninstall amux, run: amux uninstall
    EOS
  end

  test do
    assert_match "amux #{version}", shell_output("AMUX_SUPPORT_DIR=#{testpath} #{bin}/amux version")
  end
end
EOF
printf 'Wrote %s for amux %s\n' "$TAP/Formula/amux.rb" "$VERSION"
