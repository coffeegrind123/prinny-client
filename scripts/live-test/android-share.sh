#!/usr/bin/env bash
# Shares into the installed Android app and checks that it stays open and that
# the share arrives. See "Android share sheet" in context/live-testing.md.
#
#   android-share.sh              run every case
#   android-share.sh activity     only the activity-replacement cases
#   android-share.sh files        only the large files
#
# Needs a release build installed on an EMULATOR (it swipes the app away, logs
# it in and writes test files) and homeserver.sh up + seed.
#
#   ADB               adb command, default "adb"
#   ANDROID_SERIAL    the emulator, default emulator-5554
#   CDP_HOST          where `adb forward` listens, default 127.0.0.1. Set it when
#                     the adb server runs on another machine.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DIR=${PRINNY_LIVE_DIR:-/tmp/prinny-live-test}
SERIAL=${ANDROID_SERIAL:-emulator-5554}
HS_PORT=${PRINNY_HS_PORT:-8228}
CDP_HOST=${CDP_HOST:-127.0.0.1}
FORWARD_PORT=${FORWARD_PORT:-9333}
RELAY_PORT=9334
PKG=in.prinny.app
ROOM='Live Test'

# Intent.FLAG_ACTIVITY_NEW_TASK, and the same with FLAG_ACTIVITY_CLEAR_TASK.
NEW_TASK=0x10000000
CLEAR_TASK=0x10008000

case $SERIAL in
  emulator-*) ;;
  *) echo "refusing to run on $SERIAL: not an emulator" >&2; exit 1 ;;
esac

read -ra ADB_CMD <<<"${ADB:-adb}"
sh_() { "${ADB_CMD[@]}" -s "$SERIAL" shell "$@" </dev/null | tr -d '\r'; }

failed=0
pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1: $2"; failed=1; }

# The DevTools socket is named after the pid, so it changes with the process.
cdp() {
  local pid
  pid=$(sh_ pidof "$PKG") || true
  [ -n "$pid" ] || return 1
  "${ADB_CMD[@]}" -s "$SERIAL" forward "tcp:$FORWARD_PORT" \
    "localabstract:webview_devtools_remote_$pid" >/dev/null
  CDP_PORT=$RELAY_PORT CDP_PAGE=:44548 timeout 15 node "$HERE/cdp.mjs" "$@"
}

page_has() { cdp eval "document.body.innerText.includes($1)" 2>/dev/null | grep -q true; }

# wait_for SECONDS JS_STRING
wait_for() {
  local end=$((SECONDS + $1))
  while [ $SECONDS -lt $end ]; do
    if page_has "$2"; then return 0; fi
    sleep 1
  done
  return 1
}

# More than one means a replaced activity left its page running.
page_count() {
  curl -s --max-time 5 "http://127.0.0.1:$RELAY_PORT/json" | jq '[.[] | select(.type == "page")] | length'
}

in_front() { sh_ dumpsys activity activities | grep topResumedActivity | grep -q "$PKG/"; }

task_id() {
  sh_ dumpsys activity activities | grep -oE "$PKG/\.MainActivity\}? t[0-9]+" |
    grep -oE '[0-9]+$' | head -1
}

launch="am start -n $PKG/.MainActivity -a android.intent.action.MAIN -c android.intent.category.LAUNCHER"
share_text() { # TEXT FLAGS
  echo "am start -n $PKG/.MainActivity -a android.intent.action.SEND -t text/plain --es android.intent.extra.TEXT $1 -f $2"
}

# From a stopped app, so a picker left open by the last case cannot pass for the
# next one's.
open_app() {
  sh_ am force-stop "$PKG"
  sh_ "$launch" >/dev/null 2>&1
  wait_for 40 '"Message Search"' || { echo "the app did not open" >&2; exit 1; }
}

log_in() {
  "${ADB_CMD[@]}" -s "$SERIAL" reverse "tcp:$HS_PORT" "tcp:$HS_PORT" >/dev/null
  sh_ "$launch" >/dev/null 2>&1
  wait_for 40 '""' || { echo "no page to log in to" >&2; exit 1; }
  if wait_for 15 '"Message Search"'; then return; fi
  # The app refuses cleartext to anything but loopback, hence the reverse.
  jq --arg hs "http://localhost:$HS_PORT" '.hs_base_url = $hs' "$DIR/alice.json" >"$DIR/android.json"
  cdp login "$DIR/android.json"
  wait_for 40 '"Message Search"' || { echo "login did not finish" >&2; exit 1; }
}

expect_picker() { # NAME
  if ! wait_for 40 '"Share to"'; then
    if in_front; then fail "$1" "open, but the share never arrived"; else fail "$1" "the app closed"; fi
    return
  fi
  if ! in_front; then fail "$1" "not in front"; return; fi
  local pages
  pages=$(page_count)
  if [ "$pages" = 1 ]; then pass "$1"; else fail "$1" "$pages pages running"; fi
}

expect_open() { # NAME
  if wait_for 40 '"Message Search"' && in_front; then pass "$1"; else fail "$1" "the app closed"; fi
}

close_picker() {
  cdp eval "(() => {
    let el = [...document.querySelectorAll('*')]
      .find((e) => e.children.length === 0 && e.textContent === 'Share to');
    while (el && !el.querySelector('button')) el = el.parentElement;
    el?.querySelector('button').click();
    return true;
  })()" >/dev/null || true
  sleep 1
}

activity_cases() {
  open_app
  sh_ "$(share_text plain $NEW_TASK)" >/dev/null 2>&1
  expect_picker 'share, app in front (control)'

  open_app
  sh_ "$(share_text cleared $CLEAR_TASK)" >/dev/null 2>&1
  expect_picker 'share with CLEAR_TASK, app in front'
  # Live delivery, which needs the replacement page's IPC to work.
  close_picker
  if page_has '"Share to"'; then
    fail 'another share into the replaced activity' 'could not close the first picker'
  else
    sh_ "$(share_text again $NEW_TASK)" >/dev/null 2>&1
    expect_picker 'another share into the replaced activity'
  fi

  open_app
  sleep 15
  sh_ "$(share_text settled $CLEAR_TASK)" >/dev/null 2>&1
  expect_picker 'share with CLEAR_TASK, app open for a while'

  open_app
  sh_ input keyevent HOME
  sleep 2
  sh_ "$(share_text cleared $CLEAR_TASK)" >/dev/null 2>&1
  expect_picker 'share with CLEAR_TASK, app in background'

  local gap
  for gap in 0 0.3 3; do
    open_app
    sh_ "am stack remove $(task_id); sleep $gap; $(share_text swiped $NEW_TASK)" >/dev/null 2>&1
    expect_picker "share ${gap}s after a swipe-away"
  done

  open_app
  sh_ "am stack remove $(task_id); $launch" >/dev/null 2>&1
  expect_open 'launch right after a swipe-away'
}

file_cases() {
  local mb name id uri
  for mb in 30 60 95; do
    open_app
    name="prinny-share-$mb.bin"
    sh_ "dd if=/dev/urandom of=/sdcard/Download/$name bs=1048576 count=$mb 2>/dev/null
      content call --uri content://media --method scan_file --arg /sdcard/Download/$name >/dev/null"
    id=$(sh_ content query --uri content://media/external/file --projection _id:_display_name |
      grep "_display_name=$name" | grep -oE '_id=[0-9]+' | cut -d= -f2 | head -1)
    uri=content://media/external/file/$id
    # `am` grants the data URI only. A real sender's grant covers EXTRA_STREAM.
    sh_ "am start -n $PKG/.MainActivity -a android.intent.action.SEND -d $uri \
      -t application/octet-stream --eu android.intent.extra.STREAM $uri \
      --grant-read-uri-permission" >/dev/null 2>&1
    if ! wait_for 20 '"Share to"'; then
      fail "$mb MB file" 'no room picker'
      continue
    fi
    cdp eval "(async () => {
      const button = (match) => [...document.querySelectorAll('button')]
        .filter((b) => match(b.textContent.trim())).pop();
      button((t) => t.endsWith('$ROOM')).click();
      await new Promise((r) => setTimeout(r, 500));
      button((t) => t === 'Share to $ROOM').click();
    })(), true" >/dev/null
    if wait_for 90 "\"$name\""; then pass "$mb MB file"; else fail "$mb MB file" 'never reached the composer'; fi
    sh_ rm -f "/sdcard/Download/$name"
  done
}

# DevTools refuses a Host header that is a name, so cdp.mjs has to talk to
# loopback even when the forward listens elsewhere.
node -e "
  const net = require('node:net');
  net.createServer((c) => {
    const u = net.connect($FORWARD_PORT, '$CDP_HOST');
    c.pipe(u).pipe(c);
    c.on('error', () => u.destroy());
    u.on('error', () => c.destroy());
  }).listen($RELAY_PORT, '127.0.0.1');" &
relay=$!
trap 'kill $relay 2>/dev/null; "${ADB_CMD[@]}" -s "$SERIAL" forward --remove "tcp:$FORWARD_PORT" >/dev/null 2>&1 || true' EXIT

log_in
case ${1:-all} in
  activity) activity_cases ;;
  files) file_cases ;;
  all) activity_cases; file_cases ;;
  *) echo "usage: android-share.sh [activity|files]" >&2; exit 2 ;;
esac
exit $failed
