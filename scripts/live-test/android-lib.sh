# shellcheck shell=bash
# Shared by the android-*.sh checks: finding the device, reading and driving the
# app's page over DevTools, and signing in. Source it after setting HERE; it is
# not a script of its own. See "Android app on an emulator" in
# context/live-testing.md.
SERIAL=${ANDROID_SERIAL:-emulator-5554}
CDP_HOST=${CDP_HOST:-127.0.0.1}
FORWARD_PORT=${FORWARD_PORT:-9333}
RELAY_PORT=${RELAY_PORT:-9334}
PKG=in.prinny.app
MIC=android.permission.RECORD_AUDIO
CAMERA=android.permission.CAMERA
DIR=${PRINNY_LIVE_DIR:-/tmp/prinny-live-test}
HS_PORT=${PRINNY_CALL_HTTP_PORT:-8251}
LK_PORT=${PRINNY_CALL_LK_PORT:-7880}
# Who signs in, alice or bob: two devices in one call need one each.
ACCOUNT=${PRINNY_ACCOUNT:-alice}

# These checks take permissions away and stop the app, so a phone has to be
# named twice: ANDROID_SERIAL and ANDROID_PHONE_OK both its serial.
case $SERIAL in
  emulator-*) ;;
  *)
    if [ "${ANDROID_PHONE_OK:-}" != "$SERIAL" ]; then
      echo "refusing to run on $SERIAL: not an emulator (see ANDROID_PHONE_OK in $HERE/android-lib.sh)" >&2
      exit 1
    fi
    ;;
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
trap 'kill $(jobs -p) 2>/dev/null; adb_ forward --remove "tcp:$FORWARD_PORT" >/dev/null 2>&1 || true' EXIT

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

forget() { # PERMISSION... : as if never asked. Stops the app.
  for permission in "$@"; do
    adb_ shell "pm revoke $PKG $permission; pm clear-permission-flags $PKG $permission user-set user-fixed" >/dev/null
  done
}

# As the launcher does it. Started without these, Back at the first screen ends
# the app instead of leaving it in the background.
LAUNCH="am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n $PKG/.MainActivity"

open_app() {
  adb_ shell "input keyevent WAKEUP; wm dismiss-keyguard; am force-stop $PKG; logcat -c; $LAUNCH" >/dev/null
  wait_page
  if [ -n "${FRONTEND:-}" ]; then
    CDP_PORT=$RELAY_PORT node "$HERE/android-frontend.mjs" "$FRONTEND" &
    sleep 2
    cdp 'location.reload(), 0' >/dev/null
    sleep 3
    wait_page
  fi
}

# until_ SECONDS COMMAND... : yes or no, whether it held in time.
until_() {
  local end=$((SECONDS + $1))
  shift
  while [ $SECONDS -lt $end ]; do
    if "$@"; then echo yes; return; fi
    sleep 1
  done
  echo no
}

js() { cdp "$1" 2>/dev/null | grep -qx true; }
enabled() { js "!!document.querySelector('[aria-label=\"$1\"]:not([disabled])')"; }
page_says() { js "document.body.innerText.includes('$1')"; }
click_label() { cdp "document.querySelector('[aria-label=\"$1\"]').click(), true" >/dev/null; }
click_text() {
  cdp "[...document.querySelectorAll('button')].find((b) => b.innerText.trim() === '$1').click(), true" >/dev/null
}
in_settings() { adb_ shell 'dumpsys window | grep mCurrentFocus' | grep -q com.android.settings; }

# published SINCE SOURCE : whether LiveKit received that track.
published() {
  # Not grep -q: it stops at the first match, and pipefail then reports the
  # broken pipe behind it as "not published".
  docker logs --since "$1" prinny-call-livekit 2>&1 | grep "mediaTrack published.*\"$2\"" >/dev/null
}

open_call_room() {
  local room
  room=$(cat "$DIR/call-room.txt")
  open_app
  if [ "$(until_ 5 js "location.hash.startsWith('#/login')")" = yes ]; then
    jq --arg hs "http://localhost:$HS_PORT" '.hs_base_url = $hs' "$DIR/call-$ACCOUNT.json" >"$DIR/call-android-$ACCOUNT.json"
    CDP_PORT=$RELAY_PORT CDP_PAGE=:44548 node "$HERE/cdp.mjs" login "$DIR/call-android-$ACCOUNT.json"
    sleep 3
  fi
  for _ in $(seq 30); do
    cdp "location.hash = '#/home/' + encodeURIComponent('$room'), 0" >/dev/null 2>&1 || true
    if enabled 'Start voice call'; then return; fi
    sleep 1
  done
  echo 'the call room did not open' >&2
  exit 1
}

in_front() { adb_ shell 'dumpsys window | grep mCurrentFocus' | grep -F "$PKG/" >/dev/null; }

# The record of the posted notification, or nothing. The channel's own
# description is elsewhere in the dump.
ringing() { adb_ shell dumpsys notification --noredact | grep -E "NotificationRecord\(.*pkg=$PKG .*id=2 " >/dev/null; }
quiet() { ! ringing; }
peer() { bash "$HERE/call-peer.sh" "$@" >/dev/null; }
# Element Call ends an unanswered call by itself once it is declined.
calling() { bash "$HERE/call-peer.sh" screen "$1" | grep -F 'Calling' >/dev/null; }
not_calling() { ! calling "$1"; }

# button TEXT : the bounds of that button on the screen, or nothing.
# Android 17 has a notification on top only in the dump of all windows, and its
# buttons' names only as descriptions.
button() {
  adb_ shell 'for all in --windows ""; do uiautomator dump $all /sdcard/ui.xml >/dev/null 2>&1 && cat /sdcard/ui.xml; rm -f /sdcard/ui.xml; done' |
    grep -oiE "(text|content-desc)=.$1.[^>]*bounds=.\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+" |
    grep -oE '\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+$' | tr -c '0-9\n' ' ' | head -1 || true
}

# press TEXT : a button of the notification. A call's stays on top of the
# screen; Android 17 refuses to open the shade over it.
press() {
  local bounds
  bounds=$(button "$1")
  if [ -z "$bounds" ]; then
    adb_ shell cmd statusbar expand-notifications >/dev/null
    sleep 2
    bounds=$(button "$1")
  fi
  if [ -z "$bounds" ]; then
    echo "no \"$1\" in the notification" >&2
    return
  fi
  # shellcheck disable=SC2086 # four numbers
  set -- $bounds
  adb_ shell "input tap $((($1 + $3) / 2)) $((($2 + $4) / 2))" >/dev/null
}

# Android's own word on whether it feeds the app silence: a silenced capture is
# not an error, so neither the page nor LiveKit can tell. This is the list of
# captures going on; the log of past ones below it has another format.
capture() { adb_ shell dumpsys audio | grep -F "pack:$PKG -- " || true; }
not_recording() { [ -z "$(capture)" ]; }
hears() { capture | grep -F 'silenced:false' >/dev/null; }
dialog() { js "document.body.innerText.includes('Incoming Call')"; }
