#!/usr/bin/env bash
# Format lint, release build, unit and protocol tests, fixture build. No permissions needed.
# Run scripts/benchmark.py afterwards for the live checks, and scripts/browser-e2e.py for the
# browser tools. Fix lint with:
#   xcrun swift-format format -i -r Sources Tests Fixtures Package.swift
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

xcrun swift-format lint --strict -r Sources Tests Fixtures Package.swift
swift build -c release
swift test
FRIDAY_BIN="$PWD/.build/release/F.R.I.D.A.Y" python3 Tests/Protocol/test_protocol.py
if command -v node >/dev/null; then
  for script in extension/*.js; do node --check "$script"; done
  node --test Tests/Extension/*.mjs
fi
./scripts/build-fixture.sh
