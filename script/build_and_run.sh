#!/bin/bash
set -euo pipefail
KEYDOZE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$KEYDOZE_ROOT"
KEYDOZE_MODE="${1:---run}"
case "$KEYDOZE_MODE" in
  --run|--build|--release|--simulate|--probe|--verify|--logs|--telemetry|--debug) ;;
  *) echo "Unknown mode: $KEYDOZE_MODE" >&2; exit 2 ;;
esac
KEYDOZE_CONFIG=debug
if [[ "$KEYDOZE_MODE" == --release ]]; then KEYDOZE_CONFIG=release; fi
# Kill only the executable in this project's stable bundle location.
KEYDOZE_APP="$KEYDOZE_ROOT/dist/Keydoze.app"
KEYDOZE_PIDS="$(pgrep -x Keydoze)" || KEYDOZE_PGREP_STATUS=$?
if [[ "${KEYDOZE_PGREP_STATUS:-0}" -gt 1 ]]; then
  echo "Cannot inspect running apps. Build aborted before replacing the bundle." >&2
  exit 1
fi
for KEYDOZE_PID in $KEYDOZE_PIDS; do
  if ps -p "$KEYDOZE_PID" -o command= | /usr/bin/grep -Fq "$KEYDOZE_APP/Contents/MacOS/Keydoze"; then
    kill "$KEYDOZE_PID" || true
    for KEYDOZE_ATTEMPT in {1..50}; do
      if ! kill -0 "$KEYDOZE_PID" 2>/dev/null; then break; fi
      sleep 0.1
    done
    if kill -0 "$KEYDOZE_PID" 2>/dev/null; then
      echo "Keydoze did not exit. Stop it before replacing a permission-bearing app." >&2
      exit 1
    fi
  fi
done
swift build --disable-sandbox -c "$KEYDOZE_CONFIG"
KEYDOZE_BIN="$(swift build --disable-sandbox -c "$KEYDOZE_CONFIG" --show-bin-path)"
rm -rf "$KEYDOZE_APP/Contents/Resources" "$KEYDOZE_APP/Contents/Frameworks"
mkdir -p "$KEYDOZE_APP/Contents/MacOS" "$KEYDOZE_APP/Contents/Resources" "$KEYDOZE_APP/Contents/Frameworks"
cp "$KEYDOZE_BIN/Keydoze" "$KEYDOZE_APP/Contents/MacOS/Keydoze"
# The app finds Sparkle in its own bundle; the linker's absolute build-folder rpath must not ship.
while read -r KEYDOZE_RPATH; do
  install_name_tool -delete_rpath "$KEYDOZE_RPATH" "$KEYDOZE_APP/Contents/MacOS/Keydoze"
done < <(otool -l "$KEYDOZE_APP/Contents/MacOS/Keydoze" | awk '/cmd LC_RPATH/{getline;getline;if($2 ~ /^\//)print $2}')
install_name_tool -add_rpath @executable_path/../Frameworks "$KEYDOZE_APP/Contents/MacOS/Keydoze"
if [[ "$KEYDOZE_CONFIG" == release ]]; then
  strip "$KEYDOZE_APP/Contents/MacOS/Keydoze"
fi
# ditto keeps the framework's symlinks. Keydoze isn't sandboxed, so Sparkle's XPC services go unused,
# and compile-time headers/modules and foreign architectures don't need to ship.
KEYDOZE_SPARKLE="$KEYDOZE_APP/Contents/Frameworks/Sparkle.framework"
ditto "$KEYDOZE_BIN/Sparkle.framework" "$KEYDOZE_SPARKLE"
rm -rf "$KEYDOZE_SPARKLE/Versions/B/XPCServices" "$KEYDOZE_SPARKLE/XPCServices" \
       "$KEYDOZE_SPARKLE/Versions/B/Headers" "$KEYDOZE_SPARKLE/Headers" \
       "$KEYDOZE_SPARKLE/Versions/B/PrivateHeaders" "$KEYDOZE_SPARKLE/PrivateHeaders" \
       "$KEYDOZE_SPARKLE/Versions/B/Modules" "$KEYDOZE_SPARKLE/Modules"
KEYDOZE_ARCHS="$(lipo -archs "$KEYDOZE_APP/Contents/MacOS/Keydoze")"
if [[ "$KEYDOZE_ARCHS" != *" "* ]]; then
  for KEYDOZE_BIN_FILE in "$KEYDOZE_SPARKLE/Versions/B/Sparkle" \
                          "$KEYDOZE_SPARKLE/Versions/B/Autoupdate" \
                          "$KEYDOZE_SPARKLE/Versions/B/Updater.app/Contents/MacOS/Updater"; do
    if [[ "$(lipo -archs "$KEYDOZE_BIN_FILE")" == *" "* ]]; then
      lipo -thin "$KEYDOZE_ARCHS" "$KEYDOZE_BIN_FILE" -output "$KEYDOZE_BIN_FILE.thin"
      mv "$KEYDOZE_BIN_FILE.thin" "$KEYDOZE_BIN_FILE"
    fi
  done
fi
cp Resources/Info.plist "$KEYDOZE_APP/Contents/Info.plist"
cp LICENSE NOTICE PRIVACY.md Resources/Sparkle-LICENSE.txt "$KEYDOZE_APP/Contents/Resources/"
cp Resources/Keydoze.icns "$KEYDOZE_APP/Contents/Resources/Keydoze.icns"
KEYDOZE_SIGN_IDENTITY="${KEYDOZE_SIGN_IDENTITY:-}"
if [[ -z "$KEYDOZE_SIGN_IDENTITY" ]]; then
  while read -r KEYDOZE_CANDIDATE; do
    KEYDOZE_CERT="$(mktemp "${TMPDIR:-/tmp/}keydoze-cert.XXXXXX")"
    security find-certificate -Z -p -a -c "Apple Development" | awk -v h="$KEYDOZE_CANDIDATE" '
      /SHA-1 hash:/ { m = ($3 == h) }
      m && /-----BEGIN CERTIFICATE-----/, /-----END CERTIFICATE-----/ { print }
    ' > "$KEYDOZE_CERT"
    if [[ -s "$KEYDOZE_CERT" ]] && ! security verify-cert -c "$KEYDOZE_CERT" -p codeSign -R ocsp 2>&1 | grep -q 'CERT_REVOKED'; then
      rm -f "$KEYDOZE_CERT"
      KEYDOZE_SIGN_IDENTITY="$KEYDOZE_CANDIDATE"
      break
    fi
    rm -f "$KEYDOZE_CERT"
  done < <(security find-identity -v -p codesigning | awk '/Apple Development:/ && !/REVOKED/{print $2}')
fi
KEYDOZE_SIGN_OPTIONS=(--force --sign "${KEYDOZE_SIGN_IDENTITY:--}")
if [[ "$KEYDOZE_CONFIG" == release ]]; then KEYDOZE_SIGN_OPTIONS+=(--options runtime --timestamp=none); fi
script/sign_app.sh "$KEYDOZE_APP" "${KEYDOZE_SIGN_OPTIONS[@]}"
codesign --verify --strict "$KEYDOZE_APP"
case "$KEYDOZE_MODE" in
  --build|--release) echo "$KEYDOZE_APP" ;;
  --simulate) open -n "$KEYDOZE_APP" --args --simulate ;;
  --probe) open -n "$KEYDOZE_APP" --args --probe-permission "$KEYDOZE_ROOT/dist/permission-probe.json" ;;
  --verify) open -n "$KEYDOZE_APP"; sleep 1; pgrep -x Keydoze ;;
  --logs|--telemetry) open -n "$KEYDOZE_APP"; /usr/bin/log stream --info --predicate 'process == "Keydoze"' ;;
  --debug) lldb -- "$KEYDOZE_APP/Contents/MacOS/Keydoze" ;;
  --run) open -n "$KEYDOZE_APP" ;;
  *) echo "Unknown mode: $KEYDOZE_MODE" >&2; exit 2 ;;
esac
