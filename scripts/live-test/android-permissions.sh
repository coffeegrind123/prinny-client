#!/usr/bin/env bash
# Refuses permissions in the installed Android app and checks what the user is
# left with. See "Android permission prompts" in context/live-testing.md.
#
#   android-permissions.sh            both
#   android-permissions.sh location   the page is told, and Android not asked again
#   android-permissions.sh calls      a call shows what is off and offers the settings
#
# Needs a release build installed on an EMULATOR. `location` needs no login;
# `calls` signs in as alice and needs `PRINNY_CALL_EMULATOR=1 call.sh up`.
# ADB, ANDROID_SERIAL and CDP_HOST work as in android-share.sh. FRONTEND=<dist-dir>
# runs that build in the app instead of the installed frontend.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SERIAL=${ANDROID_SERIAL:-emulator-5554}
CDP_HOST=${CDP_HOST:-127.0.0.1}
FORWARD_PORT=${FORWARD_PORT:-9333}
RELAY_PORT=${RELAY_PORT:-9334}
PKG=in.prinny.app
LOCATION='android.permission.ACCESS_FINE_LOCATION android.permission.ACCESS_COARSE_LOCATION'
MIC=android.permission.RECORD_AUDIO
CAMERA=android.permission.CAMERA
DIR=${PRINNY_LIVE_DIR:-/tmp/prinny-live-test}
HS_PORT=${PRINNY_CALL_HTTP_PORT:-8251}
LK_PORT=${PRINNY_CALL_LK_PORT:-7880}

case ${1:-all} in
  all | location | calls) ;;
  *) echo "usage: $0 [location|calls]" >&2; exit 2 ;;
esac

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

open_app() {
  adb_ shell "am force-stop $PKG; logcat -c; am start -n $PKG/.MainActivity" >/dev/null
  wait_page
  if [ -n "${FRONTEND:-}" ]; then
    CDP_PORT=$RELAY_PORT node "$HERE/android-frontend.mjs" "$FRONTEND" &
    sleep 2
    cdp 'location.reload(), 0' >/dev/null
    sleep 3
    wait_page
  fi
}

ask() {
  cdp "window.__geo = 'no answer'; navigator.geolocation.getCurrentPosition(
    () => { window.__geo = 'position'; }, (e) => { window.__geo = 'code ' + e.code; }); 0" >/dev/null
}

location_cases() {
  # shellcheck disable=SC2086 # two permissions
  forget $LOCATION
  open_app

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
    jq --arg hs "http://localhost:$HS_PORT" '.hs_base_url = $hs' "$DIR/call-alice.json" >"$DIR/call-android.json"
    CDP_PORT=$RELAY_PORT CDP_PAGE=:44548 node "$HERE/cdp.mjs" login "$DIR/call-android.json"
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

video_offered() {
  js "[...document.querySelectorAll('button')].some((b) => b.innerText.trim() === 'Start Video Call' && !b.disabled)"
}

# A room that is still loading closes the menu again, so open it until it stays.
open_video_menu() {
  if video_offered; then return; fi
  cdp "[...document.querySelectorAll('[aria-label=\"More options\"]')].pop().click(), true" >/dev/null
  sleep 1
  video_offered
}

start_video() {
  if [ "$(until_ 20 open_video_menu)" = no ]; then
    echo 'no Start Video Call in the menu' >&2
    exit 1
  fi
  click_text 'Start Video Call'
}

call_cases() {
  local since
  adb_ reverse "tcp:$HS_PORT" "tcp:$HS_PORT" >/dev/null
  adb_ reverse "tcp:$LK_PORT" "tcp:$LK_PORT" >/dev/null

  forget $MIC $CAMERA
  open_call_room
  click_label 'Start voice call'
  check 'joining asks for the microphone' yes "$(until_ 20 prompt_open)"
  tap_refuse
  check 'refused at the join: shown as off' yes "$(until_ 10 enabled 'Turn on microphone')"
  check 'refused once: no settings yet' no "$(until_ 2 page_says 'Open settings')"
  click_label 'Turn on microphone'
  check 'unmuting asks again' yes "$(until_ 10 prompt_open)"
  tap_refuse
  check 'refused twice: offers the settings' yes "$(until_ 10 page_says 'Open settings')"
  check 'refused twice: the button still works' yes "$(until_ 5 enabled 'Turn on microphone')"

  # A new call, with Android refusing by itself.
  open_call_room
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  click_label 'Start voice call'
  check 'blocked at the join: offers the settings' yes "$(until_ 20 page_says 'Open settings')"
  click_text 'Open settings'
  check 'the settings open' yes "$(until_ 10 in_settings)"
  adb_ shell "pm grant $PKG $MIC; input keyevent BACK" >/dev/null
  check 'allowed there: the microphone comes on' yes "$(until_ 15 enabled 'Turn off microphone')"
  check 'allowed there: others hear it' yes "$(until_ 10 published "$since" MICROPHONE)"

  # Both are asked for at once, and the refused camera must not cost the microphone.
  adb_ shell "pm set-permission-flags $PKG $CAMERA user-set user-fixed" >/dev/null
  open_call_room
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  start_video
  check 'camera blocked: offers the settings' yes "$(until_ 20 page_says 'without your camera.')"
  check 'camera blocked: shown as off' yes "$(until_ 5 enabled 'Start camera')"
  check 'camera blocked: the microphone is on' yes "$(until_ 10 enabled 'Turn off microphone')"
  check 'camera blocked: others hear it' yes "$(until_ 10 published "$since" MICROPHONE)"
  click_text 'Open settings'
  check 'the settings open for the camera' yes "$(until_ 10 in_settings)"
  adb_ shell "pm grant $PKG $CAMERA; input keyevent BACK" >/dev/null
  check 'allowed there: the camera comes on' yes "$(until_ 15 enabled 'Stop camera')"
  check 'allowed there: others see it' yes "$(until_ 10 published "$since" CAMERA)"
  adb_ shell "am force-stop $PKG" >/dev/null
}

case ${1:-all} in all | location) location_cases ;; esac
case ${1:-all} in all | calls) call_cases ;; esac

exit $failed
