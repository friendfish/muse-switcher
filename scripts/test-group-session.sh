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

  # Verify both release (`build-app.sh`) and candidate (`build-app.sh --candidate`) entry points
  # under macOS built-in `/bin/bash` (Bash 3.2 `set -u`), confirming exact `swiftc` flags,
  # successful arm64 Mach-O linking, and distinct output bundles (`dist/` vs `dist/candidate/`).
  REAL_SWIFTC="$(command -v swiftc)"
  STAGE_ROOT="$BUILD_DIR/build-app-stage"
  STUB_BIN="$BUILD_DIR/stub-bin"
  mkdir -p \
    "$STAGE_ROOT/scripts" \
    "$STAGE_ROOT/icons" \
    "$STAGE_ROOT/tools" \
    "$STAGE_ROOT/dist-renderer" \
    "$STAGE_ROOT/dist-mobile" \
    "$STUB_BIN"
  cp "$ROOT_DIR/scripts/build-app.sh" "$STAGE_ROOT/scripts/build-app.sh"
  ln -s "$ROOT_DIR/macos" "$STAGE_ROOT/macos"
  cp "$ROOT_DIR/icons/AppIcon.icns" "$STAGE_ROOT/icons/AppIcon.icns"
  cp "$ROOT_DIR/icons/trayTemplate.png" "$STAGE_ROOT/icons/trayTemplate.png"
  cp "$ROOT_DIR/icons/trayTemplate@2x.png" "$STAGE_ROOT/icons/trayTemplate@2x.png"
  : > "$STAGE_ROOT/tools/render_icon.swift"
  echo "<!doctype html>" > "$STAGE_ROOT/dist-renderer/index.html"
  echo "<!doctype html>" > "$STAGE_ROOT/dist-mobile/index.html"

  for stub_cmd in npm swift iconutil; do
    cat > "$STUB_BIN/$stub_cmd" <<'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "$STUB_BIN/$stub_cmd"
  done

  cat > "$STUB_BIN/swiftc" <<EOF
#!/bin/bash
set -euo pipefail
printf '%s\n' "\$@" > "\$SWIFTC_ARGS_LOG"
exec "$REAL_SWIFTC" "\$@"
EOF
  chmod +x "$STUB_BIN/swiftc"

  PATH="$STUB_BIN:$PATH" SWIFTC_ARGS_LOG="$BUILD_DIR/release-swiftc.args" \
    /bin/bash "$STAGE_ROOT/scripts/build-app.sh"
  REL_OPT_COUNT="$(awk '$0 == "-O" { c++ } END { print c+0 }' "$BUILD_DIR/release-swiftc.args")"
  REL_CAND_COUNT="$(awk '$0 == "-DMUSE_POC_CANDIDATE_BUILD" { c++ } END { print c+0 }' "$BUILD_DIR/release-swiftc.args")"
  if [ "$REL_OPT_COUNT" -ne 1 ] || [ "$REL_CAND_COUNT" -ne 0 ]; then
    echo "Release build-app.sh passed unexpected swiftc flags (-O=$REL_OPT_COUNT, -DMUSE_POC_CANDIDATE_BUILD=$REL_CAND_COUNT)" >&2
    exit 1
  fi
  if [ ! -x "$STAGE_ROOT/dist/Muse Switcher.app/Contents/MacOS/MuseSwitcher" ] || [ -e "$STAGE_ROOT/dist/candidate" ]; then
    echo "Release build-app.sh did not link executable at expected dist/Muse Switcher.app path" >&2
    exit 1
  fi

  PATH="$STUB_BIN:$PATH" SWIFTC_ARGS_LOG="$BUILD_DIR/candidate-swiftc.args" \
    /bin/bash "$STAGE_ROOT/scripts/build-app.sh" --candidate
  CAND_OPT_COUNT="$(awk '$0 == "-O" { c++ } END { print c+0 }' "$BUILD_DIR/candidate-swiftc.args")"
  CAND_CAND_COUNT="$(awk '$0 == "-DMUSE_POC_CANDIDATE_BUILD" { c++ } END { print c+0 }' "$BUILD_DIR/candidate-swiftc.args")"
  if [ "$CAND_OPT_COUNT" -ne 1 ] || [ "$CAND_CAND_COUNT" -ne 1 ]; then
    echo "Candidate build-app.sh passed unexpected swiftc flags (-O=$CAND_OPT_COUNT, -DMUSE_POC_CANDIDATE_BUILD=$CAND_CAND_COUNT)" >&2
    exit 1
  fi
  if [ ! -x "$STAGE_ROOT/dist/candidate/Muse Switcher.app/Contents/MacOS/MuseSwitcher" ] || \
     [ ! -x "$STAGE_ROOT/dist/Muse Switcher.app/Contents/MacOS/MuseSwitcher" ]; then
    echo "Candidate build-app.sh did not link executable at expected dist/candidate/Muse Switcher.app path without clobbering release" >&2
    exit 1
  fi
  echo "PASS /bin/bash build-app.sh release (-O only -> dist/) and candidate (-O -DMUSE_POC_CANDIDATE_BUILD -> dist/candidate/) linked cleanly"
  rm -rf "$STAGE_ROOT"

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
