#!/usr/bin/env bash
# Writes dist/friday.rb for a release zip. Publishes nothing.
#   scripts/homebrew-formula.sh <version> <download url> <local zip>
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

[[ $# -eq 3 ]] || { echo "usage: $0 <version> <download url> <local zip>" >&2; exit 2; }
VERSION="$1" URL="$2"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must be x.y.z" >&2; exit 2; }
[[ "$URL" =~ ^https://[^\"\#\ ]+$ ]] || { echo "url must be a plain https URL" >&2; exit 2; }
SHA="$(shasum -a 256 "$3" | cut -d' ' -f1)"

mkdir -p dist
cat > dist/friday.rb <<RUBY
class Friday < Formula
  desc "Window-scoped macOS accessibility CLI and MCP server for agents"
  homepage "https://github.com/fadilhim/friday"
  url "$URL"
  version "$VERSION"
  sha256 "$SHA"

  depends_on macos: :ventura

  def install
    bin.install "F.R.I.D.A.Y" => "friday"
    (share/"friday").install "extension"
  end

  test do
    assert_match "window-scoped", shell_output("#{bin}/friday --help")
  end
end
RUBY
echo "dist/friday.rb"
