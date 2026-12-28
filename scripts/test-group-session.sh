#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/group-session.XXXXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

swiftc -parse-as-library \
  "$ROOT_DIR/macos/Sources/Models.swift" \
  "$ROOT_DIR/macos/Sources/GroupSession.swift" \
  "$ROOT_DIR/macos/Tests/GroupSessionTests.swift" \
  -o "$BUILD_DIR/GroupSessionTests"
"$BUILD_DIR/GroupSessionTests"

# Opt in on a Mac with a GUI session. The state tests above also run on Linux.
if [[ "${1:-}" == "--webkit" ]]; then
  swiftc -parse-as-library \
    "$ROOT_DIR/macos/Sources/Models.swift" \
    "$ROOT_DIR/macos/Sources/GroupSession.swift" \
    "$ROOT_DIR/macos/Sources/GroupSessionObserver.swift" \
    "$ROOT_DIR/macos/Tests/GroupDocumentTests.swift" \
    -o "$BUILD_DIR/GroupDocumentTests"
  "$BUILD_DIR/GroupDocumentTests"
fi
