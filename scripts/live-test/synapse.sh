#!/usr/bin/env bash
# Throwaway Synapse for testing registration in the real web client: token and
# email stages, with every mail caught by mailpit. See context/live-testing.md,
# "Registration (Synapse + mailpit)". Conduit (homeserver.sh) has neither.
#
#   synapse.sh up          start mailpit, Synapse and a TLS proxy; wait until it answers
#   synapse.sh token NAME  create registration token NAME (5 uses)
#   synapse.sh link        open the verification link in the newest mail
#   synapse.sh mails       list caught mail
#   synapse.sh down        remove the containers, the network and the volume
#
# The client forces https on a homeserver (cs-api.ts autoDiscovery), so Synapse
# sits behind Caddy with its own internal CA. Chrome refuses that certificate
# until you open https://host.docker.internal:8240/ once and type
# `thisisunsafe` on the warning page; after that the page's requests go through.
#
# mailpit accepts only @example.com recipients. Any other address is refused at
# SMTP, which Synapse reports as a bare 500 M_UNKNOWN: the path the client
# words as "probably a typo".
set -euo pipefail

NET=prinny-reg
SYN=prinny-reg-synapse
MAIL=prinny-reg-mail
PROXY=prinny-reg-caddy
VOL=prinny-reg-synapse
PORT=${PRINNY_SYNAPSE_PORT:-8240}
MAIL_PORT=${PRINNY_MAIL_PORT:-8239}
ADMIN_PASS=livetest-admin

if [ -f /.dockerenv ]; then
  HOST=host.docker.internal
else
  HOST=127.0.0.1
fi
HS="https://$HOST:$PORT"
MAIL_API="http://$HOST:$MAIL_PORT/api/v1"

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

admin_token() {
  curl -sk -X POST "$HS/_matrix/client/v3/login" -H 'Content-Type: application/json' \
    -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"admin\"},\"password\":\"$ADMIN_PASS\"}" |
    jq -r .access_token
}

cmd_up() {
  docker network create "$NET" >/dev/null 2>&1 || true

  if ! docker ps -a --format '{{.Names}}' | grep -qx "$MAIL"; then
    docker run -d --name "$MAIL" --network "$NET" -p "127.0.0.1:${MAIL_PORT}:8025" \
      -e 'MP_SMTP_ALLOWED_RECIPIENTS=@example\.com$' axllent/mailpit:latest >/dev/null
  fi

  if ! docker volume inspect "$VOL" >/dev/null 2>&1; then
    docker volume create "$VOL" >/dev/null
    docker run --rm -v "$VOL:/data" -e SYNAPSE_SERVER_NAME=localhost -e SYNAPSE_REPORT_STATS=no \
      matrixdotorg/synapse:latest generate >/dev/null
    # The generated file ends without a newline, so the leading blank line
    # keeps the first key out of the trailing comment.
    docker run --rm -i -v "$VOL:/data" alpine sh -c 'cat >> /data/homeserver.yaml' <<EOF

public_baseurl: $HS/
enable_registration: true
registration_requires_token: true
registrations_require_3pid:
  - email
email:
  smtp_host: $MAIL
  smtp_port: 1025
  force_tls: false
  require_transport_security: false
  enable_tls: false
  notif_from: "Prinny Test <noreply@localhost>"
  app_name: Prinny Test
rc_registration:
  per_second: 100
  burst_count: 100
rc_3pid_validation:
  per_second: 100
  burst_count: 100
EOF
  fi

  if docker ps -a --format '{{.Names}}' | grep -qx "$SYN"; then
    docker start "$SYN" >/dev/null
  else
    docker run -d --name "$SYN" --network "$NET" -v "$VOL:/data" matrixdotorg/synapse:latest >/dev/null
  fi

  if docker ps -a --format '{{.Names}}' | grep -qx "$PROXY"; then
    docker start "$PROXY" >/dev/null
  else
    docker run -d --name "$PROXY" --network "$NET" -p "127.0.0.1:${PORT}:${PORT}" caddy:2 \
      caddy reverse-proxy --from "https://host.docker.internal:${PORT}" --to "$SYN:8008" --internal-certs >/dev/null
  fi

  wait_ready
  docker exec "$SYN" register_new_matrix_user -c /data/homeserver.yaml -u admin -p "$ADMIN_PASS" -a \
    http://localhost:8008 >/dev/null 2>&1 || true
  echo "Synapse up at $HS (server name localhost), mail at http://$HOST:$MAIL_PORT/"
  echo "register page: http://127.0.0.1:5199/#/register/host.docker.internal:$PORT"
}

cmd_token() {
  local name=${1:?token name}
  curl -sk -X POST "$HS/_synapse/admin/v1/registration_tokens/new" \
    -H "Authorization: Bearer $(admin_token)" -H 'Content-Type: application/json' \
    -d "{\"token\":\"$name\",\"uses_allowed\":5}"
  echo
}

cmd_link() {
  local id link
  id=$(curl -s "$MAIL_API/messages" | jq -r '.messages[0].ID // empty')
  [ -n "$id" ] || { echo "no mail caught yet" >&2; exit 1; }
  link=$(curl -s "$MAIL_API/message/$id" | jq -r .Text | grep -o 'https://[^ ]*submit_token[^ ]*' | head -1)
  [ -n "$link" ] || { echo "newest mail has no verification link" >&2; exit 1; }
  curl -sk -o /dev/null -w "opened link: HTTP %{http_code}\n" "$link"
}

cmd_mails() {
  curl -s "$MAIL_API/messages" | jq -r '.messages[] | "\(.Created) \(.To[0].Address) \(.Subject)"'
}

cmd_down() {
  docker rm -f "$PROXY" "$SYN" "$MAIL" >/dev/null 2>&1 || true
  docker volume rm "$VOL" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  echo "removed Synapse, mailpit, proxy, volume and network"
}

case "${1:-}" in
  up) cmd_up ;;
  token) shift; cmd_token "$@" ;;
  link) cmd_link ;;
  mails) cmd_mails ;;
  down) cmd_down ;;
  *)
    sed -n '2,10p' "$0"
    exit 2
    ;;
esac
