#!/usr/bin/env bash
# Calls that reach a closed Prinny as a push. See "Calls on Android" in
# context/live-testing.md.
#
#   android-push.sh
#
# Needs `PRINNY_CALL_PUSH=1 call.sh up` in emulator or phone mode, `serve.sh
# start`, Prinny, and a debug build of the ntfy app: only that lets adb choose
# its server. Takes the variables of android-calls.sh.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/live-test/android-lib.sh
. "$HERE/android-lib.sh"

NTFY_PKG=io.heckel.ntfy.debug
NTFY_URL=http://localhost:2586
HS=$(jq -r .hs_base_url "$DIR/call-alice.json")/_matrix/client/v3
CALLER=bob
if [ "$ACCOUNT" = bob ]; then CALLER=alice; fi

# api WHO METHOD PATH [BODY]
api() {
  curl -skf -X "$2" "$HS/$3" -H "Authorization: Bearer $(jq -r .access_token "$DIR/call-$1.json")" ${4:+-d "$4"}
}
room() { cat "$DIR/$1.txt"; }
txn() { date +%s%N; }

message_shown() { adb_ shell dumpsys notification --noredact | grep "NotificationRecord(.*pkg=$PKG .*channel=prinny_messages" >/dev/null; }
no_message() { ! message_shown; }
service_says() { adb_ shell dumpsys notification --noredact | grep -A40 "NotificationRecord(.*pkg=$PKG .*id=1 " | grep "android.text=.*$1" >/dev/null; }
has_page() { adb_ shell dumpsys activity activities | grep "Hist.*$PKG/.MainActivity" >/dev/null; }
no_page() { ! has_page; }

# Takes the task away as a swipe in the overview does.
swipe_away() {
  local task
  adb_ shell input keyevent HOME >/dev/null
  sleep 2
  task=$(adb_ shell am stack list | grep -oE "taskId=[0-9]+: $PKG/" | grep -oE '[0-9]+' | head -1) || true
  if [ -n "$task" ]; then adb_ shell am stack remove "$task" >/dev/null; fi
  check "$1: Prinny is closed" yes "$(until_ 10 no_page)"
}

setup() {
  local endpoint
  adb_ reverse tcp:2586 tcp:2586 >/dev/null
  adb_ shell "pm grant $PKG $MIC; pm grant $PKG android.permission.POST_NOTIFICATIONS; pm grant $NTFY_PKG android.permission.POST_NOTIFICATIONS" >/dev/null
  adb_ shell "am force-stop $NTFY_PKG; run-as $NTFY_PKG sh -c 'mkdir -p shared_prefs; echo \"<map><string name=\\\"DefaultBaseURL\\\">$NTFY_URL</string></map>\" > shared_prefs/MainPreferences.xml'"
  adb_ shell "monkey -p $NTFY_PKG -c android.intent.category.LAUNCHER 1; dumpsys deviceidle whitelist +$NTFY_PKG" >/dev/null 2>&1
  sleep 3
  open_call_room
  endpoint=
  for _ in $(seq 30); do
    endpoint=$(cdp "window.__TAURI_INTERNALS__.invoke('plugin:unifiedpush|get_endpoint').then((r) => r.endpoint, () => '')" | tr -d '"')
    case $endpoint in "$NTFY_URL"/*) break ;; esac
    sleep 1
  done
  check 'ntfy gave Prinny an endpoint' "$NTFY_URL/" "$(grep -oE '^http://[^/]+/' <<<"$endpoint")"
  # Prinny itself registers only https endpoints.
  api "$ACCOUNT" POST pushers/set "$(jq -n --arg k "$endpoint" --arg u "http://127.0.0.1:2586/_matrix/push/v1/notify" \
    '{kind: "http", app_id: "in.prinny.app.unifiedpush", pushkey: $k, app_display_name: "Prinny", device_display_name: "live-test", lang: "en", data: {url: $u}}')" >/dev/null
}

adb_ reverse "tcp:$HS_PORT" "tcp:$HS_PORT" >/dev/null
adb_ reverse "tcp:$LK_PORT" "tcp:$LK_PORT" >/dev/null
setup

adb_ shell input keyevent HOME >/dev/null
sleep 2
peer ring $CALLER
check 'open in the background: one ring' yes "$(until_ 15 ringing)"
sleep 6
check 'and no message beside it' yes "$(until_ 1 no_message)"
peer hangup $CALLER
check 'and it stops' yes "$(until_ 15 quiet)"

swipe_away 'plain room'
check 'and does not say it is connected' yes "$(until_ 5 service_says Closed)"
peer ring $CALLER
check 'it rings' yes "$(until_ 15 ringing)"
check 'the caller is waiting' yes "$(until_ 5 calling $CALLER)"
press Decline
check 'declined: it stops' yes "$(until_ 5 quiet)"
check 'Prinny stays closed' yes "$(until_ 1 no_page)"
check 'the caller hears of it' yes "$(until_ 10 not_calling $CALLER)"

export PEER_ROOM=call-dm-encrypted
sleep 3
peer ring $CALLER
check 'encrypted room: it rings' yes "$(until_ 15 ringing)"
peer hangup $CALLER
check 'the caller gives up: it stops' yes "$(until_ 12 quiet)"

open_from_launcher() { adb_ shell "$LAUNCH" >/dev/null; wait_page; }
open_from_launcher
check 'opened afterwards: no dialog for a call that is over' no "$(sleep 10; until_ 1 dialog)"
swipe_away 'encrypted room'

# What a poll answer looks like from outside: encrypted, and refers to an event.
other=$(api $CALLER PUT "rooms/$(room $PEER_ROOM)/send/m.room.message/$(txn)" '{"msgtype":"m.text","body":"poll"}' | jq -r .event_id)
api $CALLER PUT "rooms/$(room $PEER_ROOM)/send/m.room.encrypted/$(txn)" \
  "{\"algorithm\":\"m.megolm.v1.aes-sha2\",\"ciphertext\":\"x\",\"session_id\":\"x\",\"m.relates_to\":{\"rel_type\":\"m.reference\",\"event_id\":\"$other\"}}" >/dev/null
check 'a poll answer: a message' yes "$(until_ 15 message_shown)"
check 'and no ring' no "$(until_ 4 ringing)"

sleep 2
peer ring $CALLER
check 'it rings again' yes "$(until_ 15 ringing)"
press Answer
check 'answered: Prinny starts and joins with the microphone on' yes "$(
  wait_page >/dev/null
  until_ 60 enabled 'Turn off microphone'
)"
check 'and Android lets it hear' yes "$(until_ 15 hears)"
check 'the notification is gone' yes "$(until_ 2 quiet)"
click_text 'End'
peer hangup $CALLER || true

exit $failed
