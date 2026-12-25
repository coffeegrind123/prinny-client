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
# shellcheck source=scripts/live-test/android-lib.sh
. "$HERE/android-lib.sh"

LOCATION='android.permission.ACCESS_FINE_LOCATION android.permission.ACCESS_COARSE_LOCATION'
case ${1:-all} in
  all | location | calls) ;;
  *) echo "usage: $0 [location|calls]" >&2; exit 2 ;;
esac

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
  # Android 17 starts no screen at all for it, older versions start one.
  check 'blocked request does not loop' yes "$([ "$(prompts_started)" -le 1 ] && echo yes || echo no)"
  adb_ shell "am force-stop $PKG" >/dev/null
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
  check 'joining asks for the microphone' yes "$(until_ 60 prompt_open)"
  tap_refuse
  check 'refused at the join: shown as off' yes "$(until_ 10 enabled 'Turn on microphone')"
  check 'refused once: no settings yet' no "$(until_ 2 page_says 'Open settings')"
  click_label 'Turn on microphone'
  check 'unmuting asks again' yes "$(until_ 10 prompt_open)"
  tap_refuse
  check 'refused twice: offers the settings' yes "$(until_ 10 page_says 'Open settings')"
  check 'refused twice: the button still works' yes "$(until_ 5 enabled 'Turn on microphone')"

  # Tapping beside the dialog, or Back, closes it without an answer, and Android will show
  # it again, but reports it like a permission it no longer asks about.
  forget $MIC
  open_call_room
  click_label 'Start voice call'
  check 'joining asks for the microphone again' yes "$(until_ 60 prompt_open)"
  sleep 1
  adb_ shell input tap 540 200 >/dev/null
  sleep 2
  # On Android 17 only Back closes it.
  if prompt_open; then adb_ shell input keyevent BACK >/dev/null; fi
  check 'dialog closed unanswered: no settings' no "$(until_ 5 page_says 'Open settings')"
  click_label 'Turn on microphone'
  check 'dialog closed unanswered: unmuting asks again' yes "$(until_ 10 prompt_open)"
  tap_refuse
  adb_ shell "pm set-permission-flags $PKG $MIC user-set user-fixed" >/dev/null

  # A new call, with Android refusing by itself.
  open_call_room
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  click_label 'Start voice call'
  check 'blocked at the join: offers the settings' yes "$(until_ 60 page_says 'Open settings')"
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
  check 'camera blocked: offers the settings' yes "$(until_ 60 page_says 'without your camera.')"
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
