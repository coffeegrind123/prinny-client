#!/usr/bin/env bash
# One "Link New Device" run, end to end, inside Synapse's 60 s MSC4108 window:
# starts peer.mjs as the new device, opens (or restarts) the dialog in Prinny on
# http://127.0.0.1:5199 (signed in, Settings > Devices open, cross-signing set up), screenshots
# the code, types the peer's check code, and on the MAS page Prinny opens types the peer's user
# code and grants access. MAS must already be signed in as the same user in this Chrome.
# WRONG=1 types a wrong check code first. Afterwards: $PRINNY_LIVE_DIR/link-end.png,
# peer-link.log, link-out.json.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
L=${PRINNY_LIVE_DIR:?export PRINNY_LIVE_DIR first}
export CDP_PORT=${CDP_PORT:?export CDP_PORT, the debug port of your Chrome}
C="node $HERE/../cdp.mjs"
P="CDP_PAGE=127.0.0.1:5199"
tag() { env CDP_PAGE=127.0.0.1:5199 $C eval "(()=>{const b=[...document.querySelectorAll('button')].find(b=>b.innerText.trim()===$1);if(!b)return 'none';b.setAttribute('data-t','$2');return 'ok'})()"; }
ts() { date +%T; }
rm -f $L/link-out.json $L/link-qr.png
(cd "$HERE" && NODE_TLS_REJECT_UNAUTHORIZED=0 timeout 300 node peer.mjs link $L/link-qr.png $L/link-out.json > $L/peer-link.log 2>&1; echo "exit $?" >> $L/peer-link.log) &
for i in $(seq 1 120); do grep -q READY $L/peer-link.log && break; sleep 0.5; done
echo "$(ts) peer ready"
PRINNY=$(curl -s 127.0.0.1:$CDP_PORT/json | jq -r '.[]|select(.url|contains("127.0.0.1:5199"))|.id' | head -1)
curl -s 127.0.0.1:$CDP_PORT/json/activate/$PRINNY >/dev/null
# From whatever the last run left: an error (Start again), a finished run (Done), or no dialog.
R=$(tag '"Start again"' sa)
if [ "$R" != '"ok"' ]; then
  [ "$(tag '"Done"' dn)" = '"ok"' ] && { env CDP_PAGE=127.0.0.1:5199 $C click '[data-t=dn]'; sleep 1; }
  R=$(tag '"Show QR Code"' sa)
fi
echo "$(ts) start: $R"
env CDP_PAGE=127.0.0.1:5199 $C click '[data-t=sa]'
sleep 3
env CDP_PAGE=127.0.0.1:5199 $C shot $L/link-qr.tmp.png && mv $L/link-qr.tmp.png $L/link-qr.png
echo "$(ts) qr shot"
CODE=
for i in $(seq 1 40); do CODE=$(grep -o 'CHECK CODE: [0-9]*' $L/peer-link.log | awk '{print $3}'); [ -n "$CODE" ] && break; sleep 0.5; done
echo "$(ts) check code: $CODE"
if [ -n "${WRONG:-}" ]; then
  W=$(( (10#$CODE + 1) % 100 )); W=$(printf %02d $W)
  env CDP_PAGE=127.0.0.1:5199 $C click 'form input'; env CDP_PAGE=127.0.0.1:5199 $C type "$W" 20; env CDP_PAGE=127.0.0.1:5199 $C key Enter; sleep 1
  echo "$(ts) after wrong code $W: $(env CDP_PAGE=127.0.0.1:5199 $C eval 'document.body.innerText.match(/That code does not match[^\n]*/)?.[0] ?? "no mismatch message"')"
  env CDP_PAGE=127.0.0.1:5199 $C click 'form input'; env CDP_PAGE=127.0.0.1:5199 $C chord ctrl+a; env CDP_PAGE=127.0.0.1:5199 $C key Backspace
fi
env CDP_PAGE=127.0.0.1:5199 $C click 'form input'
env CDP_PAGE=127.0.0.1:5199 $C type "$CODE" 20
env CDP_PAGE=127.0.0.1:5199 $C key Enter
sleep 2
echo "$(ts) open: $(tag '"Open the sign in page"' op)"
env CDP_PAGE=127.0.0.1:5199 $C click '[data-t=op]'
sleep 3
curl -s 127.0.0.1:$CDP_PORT/json | jq -r '.[]|select(.type=="page")|.url'
MAS=$(curl -s 127.0.0.1:$CDP_PORT/json | jq -r '[.[]|select(.type=="page" and (.url|contains("8261")) and (.url|contains("link") or contains("device")))][0].id')
echo "$(ts) mas tab: $MAS"
[ "$MAS" = null ] && { echo "no MAS tab, stopping"; exit 1; }
curl -s 127.0.0.1:$CDP_PORT/json/activate/$MAS >/dev/null
URLP=$(curl -s 127.0.0.1:$CDP_PORT/json | jq -r ".[]|select(.id==\"$MAS\")|.url" | sed 's|https://||' | cut -c1-40)
env CDP_PAGE="$URLP" $C eval 'location.href+" :: "+document.body.innerText.slice(0,600)+" :: "+[...document.querySelectorAll("button,input[type=submit]")].map(b=>b.innerText||b.value).join("|")'
UC=$(grep -A4 "sent protocol" $L/peer-link.log | grep -o "userCode: '[A-Z0-9]*'" | cut -d"'" -f2)
echo "$(ts) user code: $UC"
env CDP_PAGE="$URLP" $C click 'input[name=code]' && env CDP_PAGE="$URLP" $C type "$UC" 20
env CDP_PAGE="$URLP" $C key Enter
sleep 2
D="CDP_PAGE=8261/device"
env $D $C eval '(()=>{const c=document.querySelector("input[type=checkbox]");if(c&&!c.checked)c.click();const b=[...document.querySelectorAll("button")].find(b=>b.innerText.trim()==="Grant access");if(!b)return "no grant: "+document.body.innerText.slice(0,200);b.setAttribute("data-t","gr");return "ok, checked="+(c&&c.checked)})()'
env $D $C click '[data-t=gr]'
echo "$(ts) granted"
sleep 2
env $D $C eval 'location.href+" :: "+document.body.innerText.slice(0,300)'
for i in $(seq 1 60); do grep -q '^exit' $L/peer-link.log && break; sleep 1; done
echo "$(ts) peer:"; tail -5 $L/peer-link.log
curl -s 127.0.0.1:$CDP_PORT/json/activate/$PRINNY >/dev/null
env CDP_PAGE=127.0.0.1:5199 $C shot $L/link-end.png
