#!/usr/bin/env bash
# Throwaway MatrixRTC stack for testing calls in the real web client: Synapse
# with `matrix_rtc` transports, a LiveKit SFU, and lk-jwt-service as an
# application service, the way Synapse >= 1.167 deployments run it. See
# context/live-testing.md, "Calls (Synapse + LiveKit)". Conduit (homeserver.sh)
# has no MatrixRTC.
#
#   call.sh up      start everything, register alice, bob, carol + dave, create a shared room
#   call.sh status  the room's call members (m.rtc.member / org.matrix.msc3401.call.member) and LiveKit rooms
#   call.sh down    remove the containers, the network and the volumes
#
# Flow under test: Element Call asks the client for transports
# (CallWidgetDriver.getRtcTransports -> /rtc/transports, `m.livekit` with an
# SFU url), then for a token over the widget API (getRtcLivekitToken, MSC4533);
# Synapse forwards /rtc/livekit/* to lk-jwt-service (MSC4512), which creates
# the LiveKit room and signs the token.
#
# Media: LiveKit advertises one fixed address on its own Docker network. Inside
# the dev container, this container is attached to that network so Chrome can
# reach it over UDP; `down` detaches it again. Outside a container, the media
# ports are published on 127.0.0.1 instead.
#
# PRINNY_CALL_EMULATOR=1 (on `up`) also lets an app on an Android emulator join.
# The emulator sees its host's loopback as 10.0.2.2, so LiveKit gets that same
# address on the Docker network and media works from both. The app allows
# cleartext to loopback only and does not trust Caddy's CA, so signalling is
# ws://localhost:7880 and the homeserver is also on http://localhost:8251, both
# through `adb reverse`. lk-jwt-service runs in LiveKit's network namespace,
# where that same LiveKit URL is right too.
#
# PRINNY_CALL_LAN_IP=<the Docker host's LAN address> (on `up`, instead of the
# above) does the same for a phone on that network, and an emulator can still
# join: LiveKit gets the LAN address, and the media ports are published on it.
# That opens TCP 7881 and UDP 50100-50120 to the network until `down`; signalling
# and the homeserver stay on loopback, through `adb reverse`.
#
# PRINNY_CALL_PUSH=1 (on `up`, with one of the two above) adds an ntfy server on
# http://localhost:2586, also through `adb reverse`, for android-push.sh. It
# shares Synapse's network namespace: Synapse pushes to no private address but
# one it was told of, and the endpoint has to be the same URL for the device.
#
# Synapse sits behind Caddy (the client only talks https to a homeserver);
# accept its certificate once per fresh `up`, as for synapse.sh.
set -euo pipefail

NET=prinny-call
MEDIA_BIND=127.0.0.1
if [ -n "${PRINNY_CALL_LAN_IP:-}" ]; then
  # The rest of the script treats a phone like an emulator with another address.
  PRINNY_CALL_EMULATOR=1
  LK_IP=$PRINNY_CALL_LAN_IP
  SUBNET=${LK_IP%.*}.0/24
  MEDIA_BIND=$LK_IP
elif [ -n "${PRINNY_CALL_EMULATOR:-}" ]; then
  SUBNET=10.0.2.0/24
  LK_IP=10.0.2.2
else
  SUBNET=10.213.77.0/24
  LK_IP=10.213.77.10
fi
SYN=prinny-call-synapse
LK=prinny-call-livekit
JWT=prinny-call-jwt
PROXY=prinny-call-caddy
NTFY=prinny-call-ntfy
NTFY_PORT=2586
VOL=prinny-call-synapse
CFG=prinny-call-config
PORT=${PRINNY_CALL_HS_PORT:-8250}
HTTP_PORT=${PRINNY_CALL_HTTP_PORT:-8251}
LK_PORT=${PRINNY_CALL_LK_PORT:-7880}
LK_KEY=prinny-live
LK_SECRET=prinny-live-test-secret-0123456789abcdef
AS_TOKEN=prinny-live-as-token
HS_TOKEN=prinny-live-hs-token
PASSWORD=livetest
DIR=${PRINNY_LIVE_DIR:-/tmp/prinny-live-test}

if [ -f /.dockerenv ]; then
  HOST=host.docker.internal
  SELF=$(hostname)
else
  HOST=127.0.0.1
  SELF=
fi
HS="https://$HOST:$PORT"
# The same string for the browser and for lk-jwt-service (which turns ws:// into
# http:// for LiveKit's API): both reach it through the published port.
LK_URL="ws://$HOST:$LK_PORT"
if [ -n "${PRINNY_CALL_EMULATOR:-}" ]; then
  LK_URL="ws://localhost:$LK_PORT"
  JWT_HOST=$LK
else
  JWT_HOST=$JWT
fi

wait_ready() {
  for _ in $(seq 1 90); do
    if curl -skf --max-time 2 "$HS/_matrix/client/versions" >/dev/null; then
      return 0
    fi
    sleep 1
  done
  echo "Synapse did not answer at $HS — docker logs $SYN / $PROXY" >&2
  exit 1
}

login() {
  curl -sk -X POST "$HS/_matrix/client/v3/login" -H 'Content-Type: application/json' \
    -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"$1\"},\"password\":\"$PASSWORD\",\"initial_device_display_name\":\"live-test\"}" |
    jq --arg hs "$HS" '{user_id, access_token, device_id, hs_base_url: $hs}'
}

write_configs() {
  docker volume create "$CFG" >/dev/null
  docker run --rm -i -v "$CFG:/cfg" alpine sh -c 'cat > /cfg/registration.yaml' <<EOF
id: lk-jwt-service
as_token: "$AS_TOKEN"
hs_token: "$HS_TOKEN"
sender_localpart: _lk_jwt_service
namespaces:
  users:
    - exclusive: false
      regex: ".*"
url: null
io.element.msc4502.scopes: ["urn:matrix:client:io.element.msc4502:rooms:is_joined"]
io.element.msc4512.proxy_prefix: "rtc/livekit"
io.element.msc4512.proxy_url: "http://$JWT_HOST:8080"
EOF
  docker run --rm -i -v "$CFG:/cfg" alpine sh -c 'cat > /cfg/livekit.yaml' <<EOF
port: 7880
rtc:
  tcp_port: 7881
  port_range_start: 50100
  port_range_end: 50120
  use_external_ip: false
  node_ip: $NODE_IP
keys:
  $LK_KEY: $LK_SECRET
room:
  auto_create: false
webhook:
  api_key: $LK_KEY
  urls:
    - http://$JWT_HOST:8080/sfu_webhook
logging:
  level: info
EOF
}

write_synapse() {
  docker volume create "$VOL" >/dev/null
  docker run --rm -v "$VOL:/data" -e SYNAPSE_SERVER_NAME=localhost -e SYNAPSE_REPORT_STATS=no \
    matrixdotorg/synapse:latest generate >/dev/null
  # The generated file ends without a newline; the blank line keeps the first
  # key out of the trailing comment.
  docker run --rm -i -v "$VOL:/data" alpine sh -c 'cat >> /data/homeserver.yaml' <<EOF

public_baseurl: $HS/
ip_range_whitelist: ["127.0.0.1"]
app_service_config_files:
  - /cfg/registration.yaml
experimental_features:
  msc3266_enabled: true
  msc4143_enabled: true
  msc4222_enabled: true
  msc4502_enabled: true
  msc4512_enabled: true
max_event_delay_duration: 24h
matrix_rtc:
  transports:
    - type: m.livekit
      url: $LK_URL
  advertise_msc4195_stable: true
rc_message:
  per_second: 100
  burst_count: 200
rc_delayed_event_mgmt:
  per_second: 100
  burst_count: 200
rc_login:
  address: { per_second: 100, burst_count: 100 }
  account: { per_second: 100, burst_count: 100 }
EOF
}

cmd_up() {
  if [ -n "$SELF" ] || [ -n "${PRINNY_CALL_EMULATOR:-}" ]; then
    NODE_IP=$LK_IP
  else
    NODE_IP=127.0.0.1
  fi

  if ! docker network inspect "$NET" >/dev/null 2>&1; then
    docker network create --subnet "$SUBNET" "$NET" >/dev/null
  fi
  if [ -n "$SELF" ] && ! docker inspect "$SELF" --format '{{json .NetworkSettings.Networks}}' | grep -q "\"$NET\""; then
    # A fixed address, or it takes the first free one, which can be LiveKit's.
    docker network connect --ip "${SUBNET%.0/24}.50" "$NET" "$SELF"
  fi

  docker volume inspect "$CFG" >/dev/null 2>&1 || write_configs
  docker volume inspect "$VOL" >/dev/null 2>&1 || write_synapse

  local media=() http=()
  if [ -n "${PRINNY_CALL_EMULATOR:-}" ]; then
    http=(-p "127.0.0.1:${HTTP_PORT}:8008")
  fi
  if [ -z "$SELF" ] || [ -n "${PRINNY_CALL_EMULATOR:-}" ]; then
    media=(-p "$MEDIA_BIND:7881:7881" -p "$MEDIA_BIND:50100-50120:50100-50120/udp")
  fi

  start_or_run "$LK" --network "$NET" --ip "$LK_IP" -p "127.0.0.1:${LK_PORT}:7880" "${media[@]}" \
    -v "$CFG:/cfg:ro" livekit/livekit-server:latest --config /cfg/livekit.yaml
  local jwt_net=(--network "$NET" --add-host host.docker.internal:host-gateway)
  if [ -n "${PRINNY_CALL_EMULATOR:-}" ]; then
    jwt_net=(--network "container:$LK")
  fi
  start_or_run "$JWT" "${jwt_net[@]}" \
    -v "$CFG:/cfg:ro" \
    -e LIVEKIT_URL="$LK_URL" -e LIVEKIT_KEY="$LK_KEY" -e LIVEKIT_SECRET="$LK_SECRET" \
    -e LIVEKIT_HS_SERVER_NAME=localhost -e LIVEKIT_AS_REGISTRATION_FILE=/cfg/registration.yaml \
    -e LIVEKIT_CS_API_URL_OVERRIDES="localhost=http://$SYN:8008" -e LIVEKIT_LOG_LEVEL=debug \
    ghcr.io/element-hq/lk-jwt-service:latest
  start_or_run "$SYN" --network "$NET" "${http[@]}" -v "$VOL:/data" -v "$CFG:/cfg:ro" matrixdotorg/synapse:latest
  start_or_run "$PROXY" --network "$NET" -p "127.0.0.1:${PORT}:${PORT}" caddy:2 \
    caddy reverse-proxy --from "https://host.docker.internal:${PORT}" --to "$SYN:8008" --internal-certs

  if [ -n "${PRINNY_CALL_PUSH:-}" ]; then
    start_or_run "$NTFY" --network "container:$SYN" -e NTFY_BASE_URL="http://localhost:$NTFY_PORT" \
      -e NTFY_LISTEN_HTTP=":$NTFY_PORT" binwiederhier/ntfy serve
    start_or_run "$NTFY-port" --network "$NET" -p "127.0.0.1:$NTFY_PORT:$NTFY_PORT" alpine/socat \
      "tcp-listen:$NTFY_PORT,fork,reuseaddr" "tcp:$SYN:$NTFY_PORT"
  fi

  wait_ready
  seed
  echo "Synapse at $HS (server name localhost), LiveKit at $LK_URL, media on $NODE_IP"
}

start_or_run() {
  local name=$1
  shift
  if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
    docker start "$name" >/dev/null
  else
    docker run -d --name "$name" "$@" >/dev/null
  fi
}

seed() {
  mkdir -p "$DIR"
  for u in alice bob carol dave; do
    docker exec "$SYN" register_new_matrix_user -c /data/homeserver.yaml -u "$u" -p "$PASSWORD" --no-admin \
      http://localhost:8008 >/dev/null 2>&1 || true
  done
  for u in alice bob carol dave; do
    [ -s "$DIR/call-$u.json" ] || login "$u" >"$DIR/call-$u.json"
  done
  [ -s "$DIR/call-dm.txt" ] || seed_dm call-dm.txt '[]'
  [ -s "$DIR/call-dm-encrypted.txt" ] || seed_dm call-dm-encrypted.txt \
    '[{"type":"m.room.encryption","state_key":"","content":{"algorithm":"m.megolm.v1.aes-sha2"}}]'
  [ -s "$DIR/call-room.txt" ] && return 0

  local a room
  a=$(jq -r .access_token "$DIR/call-alice.json")
  # Members may join calls, as in rooms made with Create Room
  # (create-room/utils.ts); the preset's default of 50 says "no permission".
  room=$(curl -sk -X POST "$HS/_matrix/client/v3/createRoom" -H "Authorization: Bearer $a" \
    -H 'Content-Type: application/json' \
    -d '{"name":"Call Test","preset":"private_chat","invite":["@bob:localhost","@carol:localhost","@dave:localhost"],
      "power_level_content_override":{"events":{"org.matrix.msc3401.call.member":0,"m.rtc.member":0}}}' |
    jq -r .room_id)
  for u in bob carol dave; do
    curl -sk -X POST "$HS/_matrix/client/v3/join/$room" \
      -H "Authorization: Bearer $(jq -r .access_token "$DIR/call-$u.json")" \
      -H 'Content-Type: application/json' -d '{}' >/dev/null
  done
  echo "$room" >"$DIR/call-room.txt"
  echo "room $room; sessions $DIR/call-{alice,bob,carol,dave}.json"
}

# seed_dm FILE INITIAL_STATE : a direct chat of alice and bob. Only those ring.
seed_dm() {
  local a room u other content
  a=$(jq -r .access_token "$DIR/call-alice.json")
  room=$(curl -sk -X POST "$HS/_matrix/client/v3/createRoom" -H "Authorization: Bearer $a" \
    -H 'Content-Type: application/json' \
    -d '{"preset":"trusted_private_chat","is_direct":true,"invite":["@bob:localhost"],"initial_state":'"$2"',
      "power_level_content_override":{"events":{"org.matrix.msc3401.call.member":0,"m.rtc.member":0}}}' |
    jq -r .room_id)
  curl -sk -X POST "$HS/_matrix/client/v3/join/$room" \
    -H "Authorization: Bearer $(jq -r .access_token "$DIR/call-bob.json")" \
    -H 'Content-Type: application/json' -d '{}' >/dev/null
  for u in alice bob; do
    if [ "$u" = alice ]; then other=bob; else other=alice; fi
    content=$(curl -sk "$HS/_matrix/client/v3/user/@$u:localhost/account_data/m.direct" \
      -H "Authorization: Bearer $(jq -r .access_token "$DIR/call-$u.json")" |
      jq -c --arg o "@$other:localhost" --arg r "$room" 'if .errcode then {} else . end | .[$o] += [$r]')
    curl -sk -X PUT "$HS/_matrix/client/v3/user/@$u:localhost/account_data/m.direct" \
      -H "Authorization: Bearer $(jq -r .access_token "$DIR/call-$u.json")" \
      -H 'Content-Type: application/json' -d "$content" >/dev/null
  done
  echo "$room" >"$DIR/$1"
}

cmd_status() {
  local a room
  a=$(jq -r .access_token "$DIR/call-alice.json")
  room=$(cat "$DIR/call-room.txt")
  echo "call member state in $room:"
  curl -sk "$HS/_matrix/client/v3/rooms/$room/state" -H "Authorization: Bearer $a" |
    jq -c '.[] | select(.type | test("call.member|rtc.member")) | {type, state_key, sender, live: (.content | length > 0)}'
  echo "LiveKit rooms:"
  docker logs "$LK" 2>&1 | grep -E 'participant (joined|active|closing)|room (started|closed)' | tail -10 || true
}

cmd_down() {
  docker rm -f "$NTFY" "$NTFY-port" "$PROXY" "$SYN" "$JWT" "$LK" >/dev/null 2>&1 || true
  docker volume rm "$VOL" "$CFG" >/dev/null 2>&1 || true
  if [ -n "$SELF" ]; then
    docker network disconnect "$NET" "$SELF" >/dev/null 2>&1 || true
  fi
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -f "$DIR"/call-{alice,bob,carol,dave}.json "$DIR"/call-{room,dm,dm-encrypted}.txt
  echo "removed the call stack"
}

case "${1:-}" in
  up) cmd_up ;;
  status) cmd_status ;;
  down) cmd_down ;;
  *)
    sed -n '2,11p' "$0"
    exit 2
    ;;
esac
