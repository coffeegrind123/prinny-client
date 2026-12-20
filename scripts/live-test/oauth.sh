#!/usr/bin/env bash
# Throwaway Synapse + Matrix Authentication Service (MAS) stack, for testing
# what only an OAuth-delegated homeserver has: sign in with QR (MSC4108, 2024
# version), the device authorization grant, refresh tokens. See
# context/live-testing.md, "OAuth homeserver (Synapse + MAS)".
#
#   oauth.sh up      start everything, register alice + bob in MAS
#   oauth.sh login <user>   compat password login (through MAS), session JSON on stdout
#   oauth.sh logs    the last MAS and Synapse log lines
#   oauth.sh down    remove the containers, the network and the volumes
#
# Synapse refuses MSC4108 unless `matrix_authentication_service` is enabled, so
# Conduit (homeserver.sh) and call.sh cannot serve it.
#
# Caddy serves both with its internal CA: the homeserver at
# https://host.docker.internal:8260 and MAS at https://host.docker.internal:8261.
# The compat endpoints (/login, /logout, /refresh) go to MAS, as MAS's docs
# require. Accept the certificate of each origin once per fresh `up`.
set -euo pipefail

NET=prinny-oauth
SYN=prinny-oauth-synapse
MAS=prinny-oauth-mas
DB=prinny-oauth-db
PROXY=prinny-oauth-caddy
VOL=prinny-oauth-synapse
CFG=prinny-oauth-config
HS_PORT=${PRINNY_OAUTH_HS_PORT:-8260}
MAS_PORT=${PRINNY_OAUTH_MAS_PORT:-8261}
MAS_IMAGE=ghcr.io/element-hq/matrix-authentication-service:latest
SHARED_SECRET=prinny-live-mas-synapse-shared-secret
PASSWORD=livetest
DIR=${PRINNY_LIVE_DIR:-/tmp/prinny-live-test}

if [ -f /.dockerenv ]; then
  HOST=host.docker.internal
else
  HOST=127.0.0.1
fi
HS="https://$HOST:$HS_PORT"
# The server name is the homeserver's public host, as on a real deployment: a signed-in device
# names its server in the sign in with QR protocol message, and the new device finds the
# homeserver from that name through /.well-known/matrix/client (Synapse serves it). With
# `localhost` the new device cannot resolve it and the sign in stops there.
SERVER_NAME="$HOST:$HS_PORT"
MAS_URL="https://$HOST:$MAS_PORT"

start_or_run() {
  local name=$1
  shift
  if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
    docker start "$name" >/dev/null
  else
    docker run -d --name "$name" "$@" >/dev/null
  fi
}

wait_url() {
  for _ in $(seq 1 120); do
    if curl -skf --max-time 2 "$1" >/dev/null; then
      return 0
    fi
    sleep 1
  done
  echo "no answer at $1 — oauth.sh logs" >&2
  exit 1
}

write_configs() {
  docker volume create "$CFG" >/dev/null

  # A generated config carries fresh signing keys and an encryption secret; the
  # rest is overwritten below with yq-free sed, so keep the generated layout.
  docker run --rm "$MAS_IMAGE" config generate 2>/dev/null |
    sed -e "s|public_base: .*|public_base: $MAS_URL/|" \
      -e "s|issuer: .*|issuer: $MAS_URL/|" \
      -e "s|uri: postgresql://.*|uri: postgresql://mas:mas@$DB/mas|" \
      -e "s|homeserver: localhost:8008|homeserver: $SERVER_NAME|" \
      -e "s|secret: [A-Za-z0-9]*$|secret: $SHARED_SECRET|" \
      -e "s|endpoint: http://localhost:8008/|endpoint: http://$SYN:8008/|" \
      -e "s|minimum_complexity: 3|minimum_complexity: 0|" |
    docker run --rm -i -v "$CFG:/cfg" alpine sh -c 'cat > /cfg/mas.yaml'

  docker run --rm -i -v "$CFG:/cfg" alpine sh -c 'cat > /cfg/Caddyfile' <<EOF
{
  local_certs
}
https://$HOST:$HS_PORT {
  tls internal
  @compat path_regexp ^/_matrix/client/[^/]+/(login|logout|refresh)
  reverse_proxy @compat $MAS:8080
  reverse_proxy $SYN:8008
}
https://$HOST:$MAS_PORT {
  tls internal
  reverse_proxy $MAS:8080
}
EOF
}

write_synapse() {
  docker volume create "$VOL" >/dev/null
  docker run --rm -v "$VOL:/data" -e SYNAPSE_SERVER_NAME="$SERVER_NAME" -e SYNAPSE_REPORT_STATS=no \
    matrixdotorg/synapse:latest generate >/dev/null
  # With a port in the server name, Synapse's generator listens on that port minus 400 (7860),
  # ignoring SYNAPSE_HTTP_PORT; Caddy proxies to 8008.
  docker run --rm -v "$VOL:/data" alpine sed -i 's/^  - port: [0-9]*$/  - port: 8008/' /data/homeserver.yaml
  docker run --rm -i -v "$VOL:/data" alpine sh -c 'cat >> /data/homeserver.yaml' <<EOF

public_baseurl: $HS/
matrix_authentication_service:
  enabled: true
  endpoint: http://$MAS:8080/
  secret: "$SHARED_SECRET"
experimental_features:
  msc4108_enabled: true
  msc4108_session_ttl: 5m
rc_message:
  per_second: 100
  burst_count: 200
EOF
}

register() {
  docker exec "$MAS" mas-cli manage register-user -c /cfg/mas.yaml --yes \
    --password "$PASSWORD" --ignore-password-complexity "$1" >/dev/null 2>&1 || true
}

cmd_up() {
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null
  docker volume inspect "$CFG" >/dev/null 2>&1 || write_configs
  docker volume inspect "$VOL" >/dev/null 2>&1 || write_synapse

  start_or_run "$DB" --network "$NET" -e POSTGRES_USER=mas -e POSTGRES_PASSWORD=mas -e POSTGRES_DB=mas \
    postgres:17-alpine
  for _ in $(seq 1 60); do
    docker exec "$DB" pg_isready -U mas >/dev/null 2>&1 && break
    sleep 1
  done
  start_or_run "$MAS" --network "$NET" -v "$CFG:/cfg:ro" "$MAS_IMAGE" server -c /cfg/mas.yaml --migrate
  start_or_run "$SYN" --network "$NET" -v "$VOL:/data" matrixdotorg/synapse:latest
  start_or_run "$PROXY" --network "$NET" -p "127.0.0.1:${HS_PORT}:${HS_PORT}" \
    -p "127.0.0.1:${MAS_PORT}:${MAS_PORT}" -v "$CFG:/cfg:ro" caddy:2 caddy run --config /cfg/Caddyfile

  wait_url "$MAS_URL/.well-known/openid-configuration"
  wait_url "$HS/_matrix/client/versions"
  register alice
  register bob
  echo "Synapse at $HS (server name $SERVER_NAME), MAS at $MAS_URL; users alice, bob (password $PASSWORD)"
}

cmd_login() {
  local user=${1:?user}
  curl -sk -X POST "$HS/_matrix/client/v3/login" -H 'Content-Type: application/json' \
    -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"$user\"},\"password\":\"$PASSWORD\",\"initial_device_display_name\":\"live-test\"}" |
    jq --arg hs "$HS" '{user_id, access_token, device_id, hs_base_url: $hs}'
}

cmd_logs() {
  echo "--- $MAS"
  docker logs --tail 30 "$MAS" 2>&1
  echo "--- $SYN"
  docker logs --tail 30 "$SYN" 2>&1
}

cmd_down() {
  docker rm -f "$PROXY" "$SYN" "$MAS" "$DB" >/dev/null 2>&1 || true
  docker volume rm "$VOL" "$CFG" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  echo "removed the oauth stack"
}

case "${1:-}" in
  up) cmd_up ;;
  login) cmd_login "${2:-}" ;;
  logs) cmd_logs ;;
  down) cmd_down ;;
  *)
    sed -n '2,11p' "$0"
    exit 2
    ;;
esac
