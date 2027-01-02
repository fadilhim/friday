#!/usr/bin/env bash
# Format lint, release build, unit and protocol tests, fixture build. No permissions needed.
# Run scripts/benchmark.py afterwards for the live checks. Fix lint with:
#   xcrun swift-format format -i -r Sources Tests Fixtures Package.swift
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

xcrun swift-format lint --strict -r Sources Tests Fixtures Package.swift
swift test -c release
FRIDAY_BIN="$PWD/.build/release/friday" python3 Tests/Protocol/test_protocol.py
./scripts/build-fixture.sh
