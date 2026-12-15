#!/bin/bash
# Builds and runs the engine test (no screen-recording or mic permission needed).
set -euo pipefail
cd "$(dirname "$0")/.."
BIN="$(mktemp -d)/mixtest"
swiftc -swift-version 5 -target "$(uname -m)-apple-macos15.0" Sources/Engine.swift Tests/MixTest/main.swift -o "$BIN" 2>&1 | grep -E "error:" && exit 1 || true
"$BIN"
