#!/usr/bin/env bash
# run-tests.sh — compile + run OBScene unit tests.
#
# Runs SIX unit-test binaries sequentially:
#   1. VerifiedSetEngine retry/verify state machine (2026-04-18 bug fix).
#   2. SafeModeDialogDismisser decision logic (2026-04-18 Safe Mode auto-
#      dismissal feature — v1.26).
#   3. File-transfer copy/hash/retention destructive gate.
#   4. macOS Screen Capture wake/display recovery policy.
#   5. AppConfig forward-compatible settings decoding.
#   6. OBS startup arguments for safe profile / collection selection.
#
# Each binary is produced with `swiftc -parse-as-library` and has its own
# `@main` entrypoint, so they must be compiled separately.
#
# Usage:
#   ./scripts/run-tests.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"

mkdir -p "$BUILD_DIR"

python3 "$ROOT/scripts/test-stop-outputs.py"
python3 "$ROOT/scripts/test-restart-continuation.py"

# --- 1. VerifiedSetEngine ------------------------------------------------
VERIFIED_BIN="$BUILD_DIR/obscene-unit-tests"
echo "[test] compiling VerifiedSetEngine tests -> $VERIFIED_BIN"
xcrun swiftc \
  -parse-as-library \
  -o "$VERIFIED_BIN" \
  "$ROOT/OBScene/VerifiedSetEngine.swift" \
  "$ROOT/scripts/test-retry-verify.swift"
echo "[test] running VerifiedSetEngine tests"
"$VERIFIED_BIN"

# --- 2. SafeModeDialogDismisser ------------------------------------------
#
# The dismisser source references ActivityLog + UserNotifier from
# ConfigStore.swift, so we compile that alongside. The test only exercises
# the pure decision logic (SafeModeDismissalLogic / SafeModeDismisserEngine /
# DialogProbe), never the real AX watcher, so it runs headlessly in CI.
SAFEMODE_BIN="$BUILD_DIR/obscene-safemode-tests"
echo "[test] compiling SafeModeDialogDismisser tests -> $SAFEMODE_BIN"
xcrun swiftc \
  -parse-as-library \
  -o "$SAFEMODE_BIN" \
  "$ROOT/OBScene/FileTransferModels.swift" \
  "$ROOT/OBScene/ConfigStore.swift" \
  "$ROOT/OBScene/OBSApplicationResolver.swift" \
  "$ROOT/OBScene/SafeModeDialogDismisser.swift" \
  "$ROOT/scripts/test-safe-mode-dismisser.swift"
echo "[test] running SafeModeDialogDismisser tests"
"$SAFEMODE_BIN"

# --- 3. FileTransferEngine -----------------------------------------------
TRANSFER_BIN="$BUILD_DIR/obscene-file-transfer-tests"
echo "[test] compiling FileTransferEngine tests -> $TRANSFER_BIN"
xcrun swiftc \
  -parse-as-library \
  -o "$TRANSFER_BIN" \
  "$ROOT/OBScene/FileTransferModels.swift" \
  "$ROOT/OBScene/FileTransferEngine.swift" \
  "$ROOT/scripts/test-file-transfer-engine.swift"
echo "[test] running FileTransferEngine tests"
"$TRANSFER_BIN"

# --- 4. macOS Screen Capture recovery -----------------------------------
CAPTURE_RECOVERY_BIN="$BUILD_DIR/obscene-macos-capture-recovery-tests"
echo "[test] compiling macOS capture recovery tests -> $CAPTURE_RECOVERY_BIN"
xcrun swiftc \
  -parse-as-library \
  -o "$CAPTURE_RECOVERY_BIN" \
  "$ROOT/OBScene/OBSOutputEventPolicy.swift" \
  "$ROOT/OBScene/MacOSCaptureRecovery.swift" \
  "$ROOT/OBScene/CaptureRecoveryDiagnostics.swift" \
  "$ROOT/scripts/test-macos-capture-recovery.swift"
echo "[test] running macOS capture recovery tests"
"$CAPTURE_RECOVERY_BIN"

# --- 5. AppConfig --------------------------------------------------------
APP_CONFIG_BIN="$BUILD_DIR/obscene-app-config-tests"
echo "[test] compiling AppConfig tests -> $APP_CONFIG_BIN"
xcrun swiftc \
  -parse-as-library \
  -o "$APP_CONFIG_BIN" \
  "$ROOT/OBScene/FileTransferModels.swift" \
  "$ROOT/OBScene/ConfigStore.swift" \
  "$ROOT/scripts/test-app-config.swift"
echo "[test] running AppConfig tests"
"$APP_CONFIG_BIN"

# --- 6. OBS launch arguments --------------------------------------------
OBS_LAUNCH_ARGUMENTS_BIN="$BUILD_DIR/obscene-obs-launch-arguments-tests"
echo "[test] compiling OBS launch-argument tests -> $OBS_LAUNCH_ARGUMENTS_BIN"
xcrun swiftc \
  -parse-as-library \
  -o "$OBS_LAUNCH_ARGUMENTS_BIN" \
  "$ROOT/OBScene/OBSLaunchArguments.swift" \
  "$ROOT/scripts/test-obs-launch-arguments.swift"
echo "[test] running OBS launch-argument tests"
"$OBS_LAUNCH_ARGUMENTS_BIN"

xcrun swiftc -parse-as-library "$ROOT/OBScene/WindowZoom.swift" "$ROOT/scripts/test-window-zoom.swift" -o "$BUILD_DIR/window-zoom-tests"
"$BUILD_DIR/window-zoom-tests"
