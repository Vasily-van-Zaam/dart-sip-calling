#!/bin/sh
# Usage: tool/check.sh   or   tool/check.sh --offline
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
(
  cd "$root/packages/sip_calling"
  dart pub get "$@"
  dart format --output=none --set-exit-if-changed lib test example
  dart analyze --fatal-infos
  dart test --reporter expanded
)
(
  cd "$root/packages/sip_calling_webrtc"
  flutter pub get "$@"
  dart format --output=none --set-exit-if-changed lib test example
  flutter analyze --no-pub --fatal-infos
  flutter test --no-pub --reporter expanded test/audio_test.dart
  CHROME_EXECUTABLE="$root/tool/test_chrome.sh" flutter test --no-pub \
    --platform chrome --reporter expanded test/web_audio_test.dart
)
