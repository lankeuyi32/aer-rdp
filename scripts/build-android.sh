#!/usr/bin/env bash
set -euo pipefail

if [ -f "$HOME/.aer-rdp-env.sh" ]; then
  . "$HOME/.aer-rdp-env.sh"
fi

if [ $# -gt 1 ]; then
  echo "Usage: $0 [--debug|--release]" >&2
  exit 1
fi

MODE="debug"
if [ "${1:-}" = "--release" ]; then
  MODE="release"
elif [ "${1:-}" = "--debug" ] || [ -z "${1:-}" ]; then
  MODE="debug"
else
  echo "Usage: $0 [--debug|--release]" >&2
  exit 1
fi

if [ "$MODE" = "release" ]; then
  : "${ANDROID_KEYSTORE_PATH:?Set an absolute path to the release keystore}"
  : "${ANDROID_KEYSTORE_PASSWORD:?Missing release store password}"
  : "${ANDROID_KEY_ALIAS:?Missing release key alias}"
  : "${ANDROID_KEY_PASSWORD:?Missing release key password}"
  [[ "$ANDROID_KEYSTORE_PATH" = /* && -s "$ANDROID_KEYSTORE_PATH" ]] || {
    echo "Release keystore must be a non-empty file at an absolute path" >&2
    exit 1
  }
  bash scripts/build-rust-android.sh --release
else
  bash scripts/build-rust-android.sh
fi

flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
flutter build apk "--$MODE" --target-platform android-arm64,android-x64
