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
  ARCH="$(uname -m)"
  if [ "$ARCH" = "x86_64" ]; then
    SWIFT_TARGET="x86_64-apple-macosx14.0"
  else
    SWIFT_TARGET="arm64-apple-macosx14.0"
  fi

  swiftc -parse-as-library \
    -target "$SWIFT_TARGET" \
    "$ROOT_DIR/macos/Sources/Models.swift" \
    "$ROOT_DIR/macos/Sources/GroupSession.swift" \
    "$ROOT_DIR/macos/Sources/GroupSessionObserver.swift" \
    "$ROOT_DIR/macos/Tests/GroupDocumentTests.swift" \
    -o "$BUILD_DIR/GroupDocumentTests"
  "$BUILD_DIR/GroupDocumentTests"

  swiftc -parse-as-library \
    -DMUSE_POC_CANDIDATE_BUILD \
    -target "$SWIFT_TARGET" \
    -framework AppKit \
    -framework WebKit \
    -framework Network \
    -framework CryptoKit \
    -framework UniformTypeIdentifiers \
    -framework UserNotifications \
    "$ROOT_DIR/macos/Sources/Models.swift" \
    "$ROOT_DIR/macos/Sources/CookieAndCrypto.swift" \
    "$ROOT_DIR/macos/Sources/MuseScripts.swift" \
    "$ROOT_DIR/macos/Sources/ExternalTransport.swift" \
    "$ROOT_DIR/macos/Sources/GroupEngine.swift" \
    "$ROOT_DIR/macos/Sources/GroupThreadHelper.swift" \
    "$ROOT_DIR/macos/Sources/GroupSession.swift" \
    "$ROOT_DIR/macos/Sources/GroupSessionObserver.swift" \
    "$ROOT_DIR/macos/Sources/Updater.swift" \
    "$ROOT_DIR/macos/Sources/NativeHudToast.swift" \
    "$ROOT_DIR/macos/Sources/RelayService.swift" \
    "$ROOT_DIR/macos/Sources/RelayVaultService.swift" \
    "$ROOT_DIR/macos/Sources/UsageTracker.swift" \
    "$ROOT_DIR/macos/Sources/MuseCodeManager.swift" \
    "$ROOT_DIR/macos/Sources/MuseCodeProxy.swift" \
    "$ROOT_DIR/macos/Sources/McpGatewayService.swift" \
    "$ROOT_DIR/macos/Sources/LocalBridgeService.swift" \
    "$ROOT_DIR/macos/Sources/AppController.swift" \
    "$ROOT_DIR/macos/Tests/GroupControllerWebKitTests.swift" \
    -o "$BUILD_DIR/GroupControllerWebKitTests"
  env -u MUSE_SWITCHER_POC_GROUP_WEBVIEW "$BUILD_DIR/GroupControllerWebKitTests"
fi
