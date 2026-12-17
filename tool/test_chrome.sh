#!/bin/sh
# Only used as CHROME_EXECUTABLE for Flutter's disposable headless test profile.
set -eu
browser=${SIP_TEST_CHROME:-}
if [ -z "$browser" ]; then
  case "$(uname -s)" in
    Darwin) browser='/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' ;;
    *) browser=$(command -v google-chrome || command -v chromium || command -v chromium-browser) ;;
  esac
fi
if [ "${1:-}" = --version ]; then exec "$browser" --version; fi
case " $* " in
  *" --headless"*) ;;
  *) echo 'Only headless test sessions are supported.' >&2; exit 1 ;;
esac
case " $* " in
  *" --user-data-dir="*) ;;
  *) echo 'A temporary test profile is required.' >&2; exit 1 ;;
esac
# Web Audio oscillators need to start in a test with no human gesture.
# No permission flags, media devices or existing browser profile are used.
exec "$browser" --autoplay-policy=no-user-gesture-required --mute-audio "$@"
