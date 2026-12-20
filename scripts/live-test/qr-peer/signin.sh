#!/usr/bin/env bash
# One "Sign in with QR code" run, end to end, inside Synapse's 60 s MSC4108 window:
# registers a fresh user, signs MAS in as them, starts peer.mjs as their signed-in device,
# opens Prinny's login page on http://localhost:5199 (a tab must exist there), screenshots the
# code, types the peer's check code into Prinny, approves on MAS with the code Prinny shows.
# Needs: oauth.sh up, serve.sh start, your Chrome on $CDP_PORT with a MAS tab open.
# Afterwards: $PRINNY_LIVE_DIR/signin-end.png, peer-signin.log, signin-out.json.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
L=${PRINNY_LIVE_DIR:?export PRINNY_LIVE_DIR first}
export CDP_PORT=${CDP_PORT:?export CDP_PORT, the debug port of your Chrome}
C="node $HERE/../cdp.mjs"
ts() { date +%T; }
P() { env CDP_PAGE=localhost:5199 $C "$@"; }
tag() { P eval "(()=>{const b=[...document.querySelectorAll('button')].find(b=>b.innerText.trim()===$1);if(!b)return 'none';b.setAttribute('data-t','$2');return 'ok'})()"; }
# A fresh user per run: the peer's identity lives in memory only, so a second run on the same user
# would have to reset cross-signing, which MAS gates behind its own approval.
U=${PEER_USER:-q$(date +%H%M%S)}
docker exec prinny-oauth-mas mas-cli manage register-user -c /cfg/mas.yaml --yes --password livetest --ignore-password-complexity "$U" >/dev/null 2>&1
bash "$HERE/../oauth.sh" login "$U" > $L/bob-peer.json
echo "$(ts) peer user: $(jq -r .user_id $L/bob-peer.json)"
M=$(curl -s 127.0.0.1:$CDP_PORT/json | jq -r '[.[]|select(.type=="page" and (.url|contains("8261")))][0].id')
curl -s 127.0.0.1:$CDP_PORT/json/activate/$M >/dev/null
env CDP_PAGE=8261 $C goto https://host.docker.internal:8261/; sleep 2
env CDP_PAGE=8261 $C eval '(()=>{const b=[...document.querySelectorAll("button")].find(b=>b.innerText.trim()==="Sign out");if(b)b.click();return !!b})()' >/dev/null; sleep 2
env CDP_PAGE=8261 $C goto https://host.docker.internal:8261/login; sleep 2
env CDP_PAGE=8261 $C click 'input[name=username]' && env CDP_PAGE=8261 $C type "$U" 10 && env CDP_PAGE=8261 $C click 'input[name=password]' && env CDP_PAGE=8261 $C type livetest 10 && env CDP_PAGE=8261 $C key Enter
sleep 3
echo "$(ts) MAS: $(env CDP_PAGE=8261 $C eval 'document.body.innerText.match(/Signed in as \w+/)?.[0]')"
rm -f $L/signin-out.json $L/signin-out.json.uri $L/signin-qr.png
(cd "$HERE" && NODE_TLS_REJECT_UNAUTHORIZED=0 timeout 300 node peer.mjs signin $L/signin-qr.png $L/bob-peer.json $L/signin-out.json > $L/peer-signin.log 2>&1; echo "exit $?" >> $L/peer-signin.log) &
for i in $(seq 1 180); do grep -q READY $L/peer-signin.log && break; grep -q '^exit' $L/peer-signin.log && { cat $L/peer-signin.log; exit 1; }; sleep 0.5; done
echo "$(ts) peer ready: $(grep 'identity ready' $L/peer-signin.log)"
LH=$(curl -s 127.0.0.1:$CDP_PORT/json | jq -r '.[]|select(.url|contains("localhost:5199"))|.id' | head -1)
curl -s 127.0.0.1:$CDP_PORT/json/activate/$LH >/dev/null
P goto "http://localhost:5199/#/login/"; sleep 1; P reload; sleep 6
P eval '(()=>{const i=[...document.querySelectorAll("input")][0];i.setAttribute("data-t","hs");return i.value})()'
P click '[data-t=hs]'; P chord ctrl+a; P type 'host.docker.internal:8260' 10; P key Enter
for i in $(seq 1 20); do R=$(tag '"Sign in with QR code"' sa); [ "$R" = '"ok"' ] && break; sleep 0.5; done
echo "$(ts) start: $R"
P click '[data-t=sa]'
sleep 3
P shot $L/signin-qr.tmp.png && mv $L/signin-qr.tmp.png $L/signin-qr.png
echo "$(ts) qr shot"
CODE=
for i in $(seq 1 40); do CODE=$(grep -o 'CHECK CODE: [0-9]*' $L/peer-signin.log | awk '{print $3}'); [ -n "$CODE" ] && break; sleep 0.5; done
echo "$(ts) check code: $CODE"
for i in $(seq 1 30); do R=$(P eval '(()=>{const h=[...document.querySelectorAll("p,h1,h2,h3,h4,h5")].find(e=>e.innerText.trim()==="Enter the code shown on the other device");if(!h)return "wait";const i=h.closest("form").querySelector("input");i.setAttribute("data-t","cc");return "ok"})()'); [ "$R" = '"ok"' ] && break; sleep 0.5; done
echo "$(ts) check-code prompt: $R"
P click '[data-t=cc]' && P type "$CODE" 20 && P key Enter
for i in $(seq 1 20); do [ -s $L/signin-out.json.uri ] && break; sleep 0.5; done
URI=$(cat $L/signin-out.json.uri 2>/dev/null)
echo "$(ts) approval uri: $URI"
sleep 1
UC=$(P eval '(()=>{const h=[...document.querySelectorAll("h1,h2,h3,p,span,div")].find(e=>/^[A-Z0-9]{6}$/.test(e.innerText.trim()));return h?h.innerText.trim():document.body.innerText.slice(0,300)})()' | tr -d '"')
echo "$(ts) user code shown in Prinny: $UC"
[ -n "$URI" ] || exit 1
M=$(curl -s 127.0.0.1:$CDP_PORT/json | jq -r '[.[]|select(.type=="page" and (.url|contains("8261")))][0].id')
curl -s 127.0.0.1:$CDP_PORT/json/activate/$M >/dev/null
env CDP_PAGE=8261 $C goto "$URI"; sleep 2
env CDP_PAGE=8261/link $C click 'input[name=code]' && env CDP_PAGE=8261/link $C type "$UC" 20 && env CDP_PAGE=8261/link $C key Enter
sleep 2
D="CDP_PAGE=8261/device"
env $D $C eval '(()=>{const c=document.querySelector("input[type=checkbox]");if(c&&!c.checked)c.click();const b=[...document.querySelectorAll("button")].find(b=>b.innerText.trim()==="Grant access");if(!b)return "no grant: "+document.body.innerText.slice(0,300);b.setAttribute("data-t","gr");return "ok"})()'
env $D $C click '[data-t=gr]'
echo "$(ts) granted"
sleep 2
env $D $C eval 'document.body.innerText.slice(0,200)'
for i in $(seq 1 60); do grep -q '^exit' $L/peer-signin.log && break; sleep 1; done
echo "$(ts) peer:"; grep -v "^=>\|Received\|OAuth2\|FetchHttp" $L/peer-signin.log | tail -12
curl -s 127.0.0.1:$CDP_PORT/json/activate/$LH >/dev/null
sleep 5
P shot $L/signin-end.png
