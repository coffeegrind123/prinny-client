#!/usr/bin/env bash
# Someone to talk to: the web client in a Chrome of its own, signed in and in
# the call, for testing the other end on a device. See "Calls on Android" in
# context/live-testing.md.
#
#   call-peer.sh join [USER]       sign in (default bob) and join the call in "Call Test"
#   call-peer.sh ring [USER]       call the other one of a direct chat; PEER_ROOM=call-dm-encrypted for that one
#   call-peer.sh hangup [USER]     leave the call, and stay signed in
#   call-peer.sh screen [USER]     the text on the call's screen
#   call-peer.sh levels [USER]     how loud each of the others is right now, and the size of their video
#   call-peer.sh leave             close every peer
#
# Needs `call.sh up`, and `serve.sh start` for the page. In emulator mode the SFU
# is ws://localhost:7880 to everyone; the relay here makes that true in the
# container as well. The fake microphone beeps once a second.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DIR=${PRINNY_LIVE_DIR:-/tmp/prinny-live-test}
CMD=${1:-}
WHO=${2:-bob}
PAGE=${PRINNY_WEB_URL:-http://127.0.0.1:5199/}
LK_PORT=${PRINNY_CALL_LK_PORT:-7880}
# One Chrome per person: a hidden tab renders nothing and may be throttled.
case $WHO in
  alice) PORT=9421 ;;
  bob) PORT=9422 ;;
  carol) PORT=9423 ;;
  dave) PORT=9424 ;;
  *) echo "no such test user: $WHO" >&2; exit 2 ;;
esac
export CDP_PORT=$PORT CDP_PAGE=${PAGE#http://}
cdp() { timeout 20 node "$HERE/cdp.mjs" "$@"; }

relay() {
  local sfu
  sfu=$(docker inspect prinny-call-livekit --format '{{(index .NetworkSettings.Networks "prinny-call").IPAddress}}')
  if (exec 3<>"/dev/tcp/127.0.0.1/$LK_PORT") 2>/dev/null; then return; fi
  setsid node -e "
    const net = require('net');
    net.createServer((c) => {
      const u = net.connect($LK_PORT, '$sfu');
      c.pipe(u).pipe(c);
      c.on('error', () => u.destroy());
      u.on('error', () => c.destroy());
    }).listen($LK_PORT, '127.0.0.1');" >/dev/null 2>&1 &
  echo $! >"$DIR/peer-relay.pid"
}

# has LABEL : an enabled button of that name
has() { cdp eval "!!document.querySelector('[aria-label=\"$1\"]:not([disabled])')" 2>/dev/null | grep -x true >/dev/null; }
wait_has() {
  for _ in $(seq 40); do
    if has "$1"; then return; fi
    sleep 1
  done
  echo "$WHO: no \"$1\" button" >&2
  exit 1
}

browser() {
  if cdp eval 'document.readyState' >/dev/null 2>&1; then return; fi
  relay
  setsid google-chrome-stable --headless=new --no-sandbox --remote-debugging-port="$PORT" \
    --user-data-dir="$DIR/peer-$WHO" --use-fake-device-for-media-stream --use-fake-ui-for-media-stream \
    --autoplay-policy=no-user-gesture-required --ignore-certificate-errors --no-first-run \
    --window-size=1000,700 "$PAGE" >/dev/null 2>&1 &
  echo $! >"$DIR/peer-$WHO.pid"
  for _ in $(seq 20); do
    if cdp eval 'document.readyState' 2>/dev/null | grep complete >/dev/null; then break; fi
    sleep 1
  done
  cdp login "$DIR/call-$WHO.json"
  sleep 3
}

ring() {
  browser
  cdp eval "location.hash = '#/direct/' + encodeURIComponent('$(cat "$DIR/${PEER_ROOM:-call-dm}.txt")'), 0" >/dev/null
  wait_has 'Start voice call'
  cdp eval "document.querySelector('[aria-label=\"Start voice call\"]').click(), 0" >/dev/null
  wait_has 'Turn off microphone'
  echo "$WHO is calling"
}

hangup() {
  cdp eval "[...document.querySelectorAll('button')].find((b) => b.innerText.trim() === 'End').click(), 0" >/dev/null
}

screen() {
  cdp eval "[...document.querySelectorAll('iframe')].map((f) => f.contentDocument?.body.innerText ?? '').join(' ')"
}

join() {
  local room
  room=$(cat "$DIR/call-room.txt")
  browser
  cdp eval "location.hash = '#/home/' + encodeURIComponent('$room'), 0" >/dev/null
  wait_has 'Start voice call'
  cdp eval "document.querySelector('[aria-label=\"Start voice call\"]').click(), 0" >/dev/null
  wait_has 'Turn off microphone'
  for _ in $(seq 20); do
    if levels | grep audio >/dev/null; then break; fi
    sleep 1
  done
  echo "$WHO is in the call"
}

# Peaks over 2.5 s, so that one beep a second is always in it. 0 is digital
# silence, which is what Android feeds an app it has silenced.
levels() {
  cdp eval "(async () => {
    const frame = [...document.querySelectorAll('iframe')].find((f) => f.contentDocument?.querySelector('[data-testid]'));
    if (!frame) return 'not in a call';
    const doc = frame.contentDocument;
    const ctx = new AudioContext();
    const heard = [...doc.querySelectorAll('audio')].filter((a) => a.srcObject?.getAudioTracks().length).map((a) => {
      const node = ctx.createAnalyser();
      node.fftSize = 2048;
      ctx.createMediaStreamSource(a.srcObject).connect(node);
      return { node, peak: 0 };
    });
    const buffer = new Float32Array(2048);
    const end = Date.now() + 2500;
    while (Date.now() < end) {
      heard.forEach((h) => {
        h.node.getFloatTimeDomainData(buffer);
        h.peak = buffer.reduce((max, v) => Math.max(max, Math.abs(v)), h.peak);
      });
      await new Promise((r) => setTimeout(r, 30));
    }
    await ctx.close();
    const video = [...doc.querySelectorAll('video')].map((v) => v.videoWidth + 'x' + v.videoHeight + '@' + v.getVideoPlaybackQuality().totalVideoFrames);
    return JSON.stringify({ audio: heard.map((h) => Number(h.peak.toFixed(4))), video });
  })()"
}

leave() {
  local pidfile
  for pidfile in "$DIR"/peer-*.pid; do
    [ -e "$pidfile" ] || continue
    kill -- "-$(cat "$pidfile")" 2>/dev/null || true
    rm -f "$pidfile"
  done
  sleep 1
  rm -rf "$DIR"/peer-alice "$DIR"/peer-bob "$DIR"/peer-carol "$DIR"/peer-dave
}

case $CMD in
  join | ring | hangup | screen | levels | leave) $CMD ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
