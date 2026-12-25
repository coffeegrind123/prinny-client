#!/usr/bin/env bash
# Refuses the location in the installed Android app and checks that the page is
# told, and that the app does not ask again by itself. See "Android permission
# prompts" in context/live-testing.md.
#
# Needs a release build installed on an EMULATOR. No login and no homeserver.
# ADB, ANDROID_SERIAL and CDP_HOST work as in android-share.sh.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SERIAL=${ANDROID_SERIAL:-emulator-5554}
CDP_HOST=${CDP_HOST:-127.0.0.1}
FORWARD_PORT=${FORWARD_PORT:-9333}
RELAY_PORT=${RELAY_PORT:-9334}
PKG=in.prinny.app
LOCATION='android.permission.ACCESS_FINE_LOCATION android.permission.ACCESS_COARSE_LOCATION'

case $SERIAL in
  emulator-*) ;;
  *) echo "refusing to run on $SERIAL: not an emulator" >&2; exit 1 ;;
esac

read -ra ADB_CMD <<<"${ADB:-adb}"
adb_() { "${ADB_CMD[@]}" -s "$SERIAL" "$@" </dev/null | tr -d '\r'; }
cdp() { CDP_PORT=$RELAY_PORT CDP_PAGE=:44548 timeout 15 node "$HERE/cdp.mjs" eval "$1"; }

# WebView's DevTools answers only to a localhost Host header.
node -e "
  const net = require('net');
  net.createServer((c) => {
    const u = net.connect($FORWARD_PORT, '$CDP_HOST');
    c.pipe(u).pipe(c);
    c.on('error', () => u.destroy());
    u.on('error', () => c.destroy());
  }).listen($RELAY_PORT, '127.0.0.1');" &
relay=$!
trap 'kill $relay 2>/dev/null; adb_ forward --remove "tcp:$FORWARD_PORT" >/dev/null 2>&1 || true' EXIT

failed=0
check() { # NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: expected $2, got $3"; failed=1; fi
}

prompt_open() { adb_ shell 'dumpsys window | grep mCurrentFocus' | grep -q GrantPermissionsActivity; }
prompts_started() { adb_ shell 'logcat -d -s ActivityTaskManager:I' | grep -c 'START.*REQUEST_PERMISSIONS' || true; }

# tap_refuse : taps whichever refuse button the dialog has.
tap_refuse() {
  local bounds
  bounds=$(adb_ shell 'uiautomator dump /sdcard/ui.xml >/dev/null; cat /sdcard/ui.xml' |
    grep -oE 'id/permission_deny[a-z_]*button.[^>]*bounds=.\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+' |
    grep -oE '\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+$' | tr -c '0-9\n' ' ' | head -1)
  # shellcheck disable=SC2086 # four numbers
  set -- $bounds
  adb_ shell "input tap $((($1 + $3) / 2)) $((($2 + $4) / 2))" >/dev/null
}

wait_page() {
  local pid
  for _ in $(seq 20); do
    pid=$(adb_ shell "pidof $PKG" | tr -dc '0-9') || true
    if [ -n "$pid" ]; then
      adb_ forward "tcp:$FORWARD_PORT" "localabstract:webview_devtools_remote_$pid" >/dev/null
      if cdp 'document.readyState' 2>/dev/null | grep -q complete; then return 0; fi
    fi
    sleep 1
  done
  echo 'no page' >&2
  exit 1
}

ask() {
  cdp "window.__geo = 'no answer'; navigator.geolocation.getCurrentPosition(
    () => { window.__geo = 'position'; }, (e) => { window.__geo = 'code ' + e.code; }); 0" >/dev/null
}

for permission in $LOCATION; do
  adb_ shell "pm revoke $PKG $permission; pm clear-permission-flags $PKG $permission user-set user-fixed" >/dev/null
done
adb_ shell "am force-stop $PKG; logcat -c; am start -n $PKG/.MainActivity" >/dev/null
wait_page

for refusal in first second; do
  adb_ shell 'logcat -c' >/dev/null
  ask
  for _ in $(seq 15); do if prompt_open; then break; fi; sleep 1; done
  check "$refusal request shows the dialog" yes "$(prompt_open && echo yes || echo no)"
  tap_refuse
  sleep 4
  check "$refusal refusal reaches the page" '"code 1"' "$(cdp 'window.__geo' | tr -d '\n' || true)"
  check "$refusal refusal is not asked again" 1 "$(prompts_started)"
done

# Android answers this one itself, without a dialog.
adb_ shell 'logcat -c' >/dev/null
ask
sleep 4
check 'blocked request is refused' '"code 1"' "$(cdp 'window.__geo' | tr -d '\n' || true)"
check 'blocked request does not loop' 1 "$(prompts_started)"
adb_ shell "am force-stop $PKG" >/dev/null

exit $failed
