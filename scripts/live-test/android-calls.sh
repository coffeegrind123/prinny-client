#!/usr/bin/env bash
# What Android does with a call in the installed app. See "Calls on Android" in
# context/live-testing.md.
#
#   android-calls.sh              all of them
#   android-calls.sh back         Back at the first screen leaves the call running
#   android-calls.sh background   the microphone stays on behind another app, and is let go of afterwards
#   android-calls.sh buttons      the call can be seen, and no button that cannot work here
#   android-calls.sh device       with a microphone chosen in Settings, one refusal is one dialog
#   android-calls.sh keyboard     the page shrinks above the keyboard
#   android-calls.sh ring         a call rings behind another app, and stops when it should
#   android-calls.sh ring-states  in front, with the screen off, run out, and answered by another app
#   android-calls.sh reload       the page keeps clear of the status bar after a reload
#   android-calls.sh service      the background service has no time limit, and its watchdog is set
#
# Needs what `android-permissions.sh calls` needs, and takes the same variables.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/live-test/android-lib.sh
. "$HERE/android-lib.sh"

case ${1:-all} in
  all | back | background | buttons | device | keyboard | reload | ring | ring-states | service) ;;
  *) echo "usage: $0 [back|background|buttons|device|keyboard|reload|ring|ring-states|service]" >&2; exit 2 ;;
esac

# ServiceInfo.FOREGROUND_SERVICE_TYPE_*
MICROPHONE=0x80
SPECIAL_USE=0x40000000

# Android's own word on whether it feeds the app silence: a silenced capture is
# not an error, so neither the page nor LiveKit can tell. This is the list of
# captures going on; the log of past ones below it has another format.
capture() { adb_ shell dumpsys audio | grep -F "pack:$PKG -- " || true; }
not_recording() { [ -z "$(capture)" ]; }
hears() { capture | grep -F 'silenced:false' >/dev/null; }

service() { adb_ shell dumpsys activity services "$PKG/.ForegroundService"; }
service_is() { service | grep -F "$1" >/dev/null; }
# Android 13 and older do not print the types; there `hears` has to do.
# Android 14 prints them without the 0x.
service_types() { service | grep -oE ' types=(0x)?[0-9A-Fa-f]+' | head -1 | sed -E 's/ types=(0x)?0*/0x/'; }
uses_microphone() {
  local types
  types=$(service_types)
  if [ -z "$types" ]; then hears; else [ $((types & MICROPHONE)) -ne 0 ]; fi
}
no_microphone_type() { ! uses_microphone; }
watchdog_set() { adb_ shell dumpsys alarm | grep -F "$PKG/.ForegroundService" >/dev/null; }
keyboard_open() { adb_ shell dumpsys input_method | grep -F 'mInputShown=true' >/dev/null; }
top_padding() { cdp 'getComputedStyle(document.body).paddingTop'; }

in_front() { adb_ shell 'dumpsys window | grep mCurrentFocus' | grep -F "$PKG/" >/dev/null; }

start_call() {
  adb_ shell "pm grant $PKG $MIC" >/dev/null
  open_call_room
  click_label 'Start voice call'
  check 'the call starts with the microphone on' yes "$(until_ 60 enabled 'Turn off microphone')"
}

background_case() {
  start_call
  check 'in front: Android lets it hear' yes "$(until_ 15 hears)"
  check 'the service says it uses the microphone' yes "$(until_ 5 uses_microphone)"
  adb_ shell input keyevent HOME >/dev/null
  # Android 13 takes the microphone away 7 seconds after the app is left.
  sleep 15
  check 'behind another app: Android lets it hear' yes "$(until_ 5 hears)"
  # Ends the call from there, as when the others leave or the app is on another screen.
  click_text 'End'
  check 'after the call: the microphone is let go of' yes "$(until_ 15 not_recording)"
  check 'after the call: so is the service type' yes "$(until_ 15 no_microphone_type)"
}

# The service that keeps the connection. No call needed.
service_case() {
  open_call_room
  check 'the service runs in the foreground' yes "$(until_ 15 service_is 'isForeground=true')"
  if [ "$(adb_ shell getprop ro.build.version.sdk)" -ge 34 ]; then
    # dataSync ends in a crash after 6 hours in the background (Android 15).
    check 'it is not of a type with a time limit' "$SPECIAL_USE" "$(service_types)"
  fi
  check 'the watchdog alarm is set' yes "$(until_ 5 watchdog_set)"
}

# CHAT_ROOM: a room without a call, when the call room still has one.
# The page has to shrink above the keyboard, not slide up behind the clock.
keyboard_case() {
  local before spot
  open_call_room
  # A room with a call going on shows the call; the chat is behind a button.
  if ! js "!!document.querySelector('[data-slate-editor]')"; then
    if [ -n "${CHAT_ROOM:-}" ]; then
      cdp "location.hash = '#/home/' + encodeURIComponent('$CHAT_ROOM'), 0" >/dev/null
    fi
    sleep 3
  fi
  # Only an emulator has a keyboard attached, and a phone's settings are its owner's.
  case $SERIAL in emulator-*) adb_ shell settings put secure show_ime_with_hard_keyboard 1 >/dev/null ;; esac
  before=$(cdp innerHeight)
  spot=$(cdp "(() => {
    const { x, y, height } = document.querySelector('[data-slate-editor]').getBoundingClientRect();
    return [x + 30, y + height / 2].map((v) => Math.round(v * devicePixelRatio)).join(' ');
  })()" | tr -d '"')
  # shellcheck disable=SC2086 # two numbers
  adb_ shell input tap $spot >/dev/null
  check 'the keyboard opens' yes "$(until_ 10 keyboard_open)"
  sleep 2
  check 'the page gets shorter' yes "$(until_ 5 js "innerHeight < $before")"
  check 'and is not moved' yes "$(until_ 5 js 'visualViewport.offsetTop === 0')"
  adb_ shell input keyevent BACK >/dev/null
  check 'the page gets its height back' yes "$(until_ 5 js "innerHeight === $before")"
}

# Older WebViews lose the safe area when the page reloads.
reload_case() {
  local before
  open_call_room
  before=$(top_padding)
  check 'the page starts below the status bar' no "$([ "$before" = '"0px"' ] && echo yes || echo no)"
  cdp 'location.reload(), 0' >/dev/null
  sleep 3
  wait_page
  sleep 3
  check 'and so it does after a reload' "$before" "$(top_padding)"
}

back_case() {
  start_call
  # As many as there is history, and one for the first screen.
  for _ in $(seq 6); do
    adb_ shell input keyevent BACK >/dev/null
    sleep 1
    if ! in_front; then break; fi
  done
  check 'Back leaves the app' no "$(until_ 1 in_front)"
  sleep 3
  check 'the call goes on' yes "$(until_ 5 enabled 'Turn off microphone')"
}

buttons_case() {
  start_call
  check 'the camera button is there' yes "$(until_ 10 enabled 'Start camera')"
  check 'the call is in front of the page' yes "$(until_ 20 js "(() => {
    const frame = document.querySelector('[data-call-embed-container] iframe');
    const { x, y, width, height } = frame.getBoundingClientRect();
    return document.elementFromPoint(x + width / 2, y + height / 2) === frame;
  })()")"
  check 'no screen share button' no "$(until_ 5 enabled 'Start screenshare')"
}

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

# Bob calls; the app is alice, or the other way round with PRINNY_ACCOUNT=bob.
ring_case() {
  local caller=bob
  if [ "$ACCOUNT" = bob ]; then caller=alice; fi
  adb_ shell "pm grant $PKG $MIC; pm grant $PKG android.permission.POST_NOTIFICATIONS" >/dev/null
  open_call_room
  adb_ shell input keyevent HOME >/dev/null
  sleep 3

  peer ring $caller
  check 'behind another app: it rings' yes "$(until_ 15 ringing)"
  peer hangup $caller
  check 'the caller gives up: it stops' yes "$(until_ 15 quiet)"

  sleep 3
  peer ring $caller
  check 'it rings again' yes "$(until_ 15 ringing)"
  check 'the caller is waiting' yes "$(until_ 5 calling $caller)"
  press Decline
  check 'declined: it stops' yes "$(until_ 5 quiet)"
  check 'and the app stays in the background' no "$(until_ 2 in_front)"
  check 'and the caller hears of it' yes "$(until_ 10 not_calling $caller)"

  sleep 3
  peer ring $caller
  check 'it rings a third time' yes "$(until_ 15 ringing)"
  press Answer
  check 'answered: the app comes to the front' yes "$(until_ 10 in_front)"
  check 'the notification is gone' yes "$(until_ 5 quiet)"
  check 'and the call is joined with the microphone on' yes "$(until_ 60 enabled 'Turn off microphone')"
  check 'and Android lets it hear' yes "$(until_ 15 hears)"
  adb_ shell input keyevent HOME >/dev/null
  sleep 15
  check 'also behind another app' yes "$(until_ 5 hears)"
  click_text 'End'
  peer hangup $caller || true
}

awake() { adb_ shell dumpsys power | grep -F 'mWakefulness=Awake' >/dev/null; }
dialog() { js "document.body.innerText.includes('Incoming Call')"; }
in_call() { js "!!document.querySelector('[data-call-embed-container] iframe')"; }

# ring_for SECONDS CALLER : a ring without a caller behind it, which nobody calls off.
ring_for() {
  local token room url now ref
  token=$(jq -r .access_token "$DIR/call-$2.json")
  room=$(cat "$DIR/call-dm.txt")
  url="$(jq -r .hs_base_url "$DIR/call-$2.json")/_matrix/client/v3/rooms/$room"
  now=$(date +%s%3N)
  ref=$(curl -sk "$url/messages?dir=b&limit=1" -H "Authorization: Bearer $token" | jq -r '.chunk[0].event_id')
  curl -skf -X PUT "$url/send/org.matrix.msc4075.rtc.notification/$now" -H "Authorization: Bearer $token" \
    -d "{\"lifetime\":$1000,\"sender_ts\":$now,\"notification_type\":\"ring\",\"m.mentions\":{\"room\":true,\"user_ids\":[]},
      \"m.relates_to\":{\"rel_type\":\"m.reference\",\"event_id\":\"$ref\"}}" >/dev/null
}

ring_states_case() {
  local caller=bob
  if [ "$ACCOUNT" = bob ]; then caller=alice; fi
  adb_ shell "pm grant $PKG $MIC; pm grant $PKG android.permission.POST_NOTIFICATIONS" >/dev/null
  open_call_room

  ring_for 12 $caller
  check 'in front: the dialog' yes "$(until_ 10 dialog)"
  check 'and no notification' no "$(until_ 2 ringing)"
  # The clocks here and on the device can be seconds apart.
  check 'the dialog closes when the ring runs out' no "$(sleep 15; until_ 1 dialog)"

  adb_ shell input keyevent HOME >/dev/null
  sleep 3
  ring_for 12 $caller
  check 'behind another app: it rings' yes "$(until_ 10 ringing)"
  sleep 12
  check 'and stops when the ring runs out' yes "$(until_ 8 quiet)"

  ring_for 40 $caller
  check 'it rings again' yes "$(until_ 10 ringing)"
  # Any app can start MainActivity. Answering takes the token of the notification's own button.
  adb_ shell "am start -n $PKG/.MainActivity -a in.prinny.app.CALL_ANSWER --es callToken x" >/dev/null 2>&1
  check 'another app cannot answer: the dialog' yes "$(until_ 10 dialog)"
  check 'and no call' no "$(until_ 3 in_call)"
  click_text 'Reject'

  adb_ shell 'input keyevent HOME; sleep 1; input keyevent SLEEP' >/dev/null
  check 'the screen is off' no "$(sleep 4; until_ 1 awake)"
  ring_for 20 $caller
  check 'with the screen off: it rings' yes "$(until_ 10 ringing)"
  check 'and the screen turns on' yes "$(until_ 5 awake)"
  sleep 2
  check 'and it is still ringing' yes "$(until_ 2 ringing)"
  adb_ shell 'input keyevent WAKEUP; wm dismiss-keyguard' >/dev/null
}

# With a device chosen, LiveKit asks a second time as soon as the first request
# fails, and a second refusal is Android's last.
device_case() {
  forget $MIC
  open_call_room
  cdp "localStorage.setItem('matrix-setting-audio-input', JSON.stringify('chosen-device')), 0" >/dev/null
  adb_ shell logcat -c >/dev/null
  click_label 'Start voice call'
  check 'joining asks for the microphone' yes "$(until_ 60 prompt_open)"
  tap_refuse
  sleep 5
  check 'one refusal is one dialog' 1 "$(prompts_started)"
  check 'and no second one is open' no "$(until_ 1 prompt_open)"
  cdp "localStorage.removeItem('matrix-setting-audio-input'), 0" >/dev/null
}

adb_ reverse "tcp:$HS_PORT" "tcp:$HS_PORT" >/dev/null
adb_ reverse "tcp:$LK_PORT" "tcp:$LK_PORT" >/dev/null
case ${1:-all} in all | back) back_case ;; esac
case ${1:-all} in all | background) background_case ;; esac
case ${1:-all} in all | buttons) buttons_case ;; esac
case ${1:-all} in all | device) device_case ;; esac
case ${1:-all} in all | keyboard) keyboard_case ;; esac
case ${1:-all} in all | reload) reload_case ;; esac
case ${1:-all} in all | ring) ring_case ;; esac
case ${1:-all} in all | ring-states) ring_states_case ;; esac
case ${1:-all} in all | service) service_case ;; esac

exit $failed
