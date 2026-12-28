#!/bin/bash
# The public sensor login may send readings and nothing else. Starts the broker on its own.
set -u
cd "$(dirname "$0")/../.."
DIR=$(mktemp -d)
export DATA_DIR="$DIR" COMPOSE_PROJECT_NAME=wesense-login-test
sed 's/=CHANGEME/=test-only-password1/' .env.sample > "$DIR/env"
cat >> "$DIR/env" <<EOF
COMPOSE_PROFILES=hub
MQTT_USER=owner
MQTT_PASSWORD=owner-password-1
EMQX_DASHBOARD_PASSWORD=dashboard-password-1
PUID=$(id -u)
PGID=$(id -g)
PORT_MQTT=21883
PORT_MQTT_TLS=28883
PORT_MQTT_WSS=28084
EOF
compose() { docker compose --env-file "$DIR/env" -f docker-compose.yml "$@"; }
trap 'compose down -v >/dev/null 2>&1' EXIT

# From the Docker network, not from inside the broker: it trusts its own address completely.
client() {
  local tool=$1; shift
  local net; net=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{end}}' wesense-emqx)
  docker run --rm -i --network "$net" eclipse-mosquitto:2 "$tool" -h wesense-emqx "$@"
}
OWNER=(-u owner -P owner-password-1)
PUBLIC=(-u public-sensor -P wesense-public)
fail=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
start() {   # start <public sensors true|false>
  MQTT_PUBLIC_SENSORS=$1 compose up -d --no-deps emqx >/dev/null 2>&1 || { echo "FAIL  the broker did not start"; exit 1; }
  for _ in $(seq 1 60); do client mosquitto_pub "${OWNER[@]}" -t t -m x >/dev/null 2>&1 && break; sleep 3; done
  sleep 10   # passwords are re-applied once the API is up
}
heard() {   # heard <login array name> <file>: listen to everything for 12 s
  local -n login=$1
  client mosquitto_sub "${login[@]}" -t 'wesense/#' -v -W 12 > "$2" 2>/dev/null &
  sleep 4
}

start true
heard OWNER "$DIR/owner"
client mosquitto_pub "${PUBLIC[@]}" -t wesense/v2/wifi/nz/auk/board_1 -m reading
client mosquitto_pub "${PUBLIC[@]}" -t wesense/v2/wifi/nz/auk/board_1/command/system/restart -m command
client mosquitto_pub "${PUBLIC[@]}" -t wesense/decoded/wesense/nz/auk/board_1 -m forged
client mosquitto_pub "${OWNER[@]}" -t wesense/v2/wifi/nz/auk/board_1/command/system/status -m owner-command
wait
check "the public login can send readings" 'grep -q " reading$" "$DIR/owner"'
check "it cannot command a board" '! grep -q " command$" "$DIR/owner"'
check "it cannot publish decoded readings" '! grep -q forged "$DIR/owner"'
check "your own login still can" 'grep -q owner-command "$DIR/owner"'

heard PUBLIC "$DIR/public"
client mosquitto_pub "${OWNER[@]}" -t wesense/v2/wifi/nz/auk/board_1 -m secret
wait
check "the public login cannot read" '! grep -q secret "$DIR/public"'

# What a board with an owner needs, and no more: its signed commands, its replies, and the note
# that puts it on the owner's list.
BOARD=wesense/v2/wifi/nz/auk/board_1
NOTE=wesense/own/$(printf 'a%.0s' $(seq 64))/b8f862d9201c
client mosquitto_sub "${PUBLIC[@]}" -t $BOARD/signed -v -W 10 > "$DIR/board" 2>/dev/null &
heard OWNER "$DIR/replies"
client mosquitto_pub "${OWNER[@]}" -t $BOARD/signed -m passed-on
client mosquitto_pub "${PUBLIC[@]}" -t $BOARD/signed -m from-a-stranger
client mosquitto_pub "${PUBLIC[@]}" -t $BOARD/status/command -m board-reply
client mosquitto_pub "${PUBLIC[@]}" -t $NOTE -m board-note
wait
check "a board on the public login receives its signed commands" 'grep -q passed-on "$DIR/board"'
check "only the station can send them" '! grep -q from-a-stranger "$DIR/replies"'
check "it can reply" 'grep -q board-reply "$DIR/replies"'
client mosquitto_pub "${PUBLIC[@]}" -r -t $NOTE -m kept-note
check "it can say who owns it" 'client mosquitto_sub "${OWNER[@]}" -t wesense/own/+/+ -v -W 3 2>/dev/null | grep -q kept-note'

# $ topics are not matched by "#", and $delayed/... publishes to the real topic later.
heard OWNER "$DIR/dollar"
client mosquitto_pub "${PUBLIC[@]}" -t '$delayed/1/wesense/v2/wifi/nz/auk/board_1/command/system/restart' -m delayed-command
wait
check "it cannot command a board by delayed publishing" '! grep -q delayed-command "$DIR/dollar"'
# Connecting under another client's ID must not knock that client off.
ids() { docker exec wesense-emqx emqx ctl clients list; }
(sleep 25) | client mosquitto_pub "${OWNER[@]}" -i wesense-service -l -t wesense/test >/dev/null 2>&1 &
sleep 5
(sleep 15) | client mosquitto_pub "${PUBLIC[@]}" -i wesense-service -l -t wesense/v2/wifi/nz/auk/board_1 >/dev/null 2>&1 &
(sleep 15) | client mosquitto_pub "${PUBLIC[@]}" -i wesense-service -l -t wesense/v2/wifi/nz/auk/board_1 >/dev/null 2>&1 &
sleep 7
ids > "$DIR/ids"
check "it cannot take over your connection" 'grep -q "Client(wesense-service, username=owner" "$DIR/ids"'
check "nor another public one: each gets an ID of its own" \
  '[ "$(grep -c "Client(pub-.\{8\}-wesense-service, username=public-sensor" "$DIR/ids")" = 2 ]'
wait

# A renamed station login: the old one stops working, logins added by hand stay.
USERS=/api/v5/authentication/password_based%3Abuilt_in_database/users
docker exec -i wesense-emqx sh -s <<EOF >/dev/null
api=http://127.0.0.1:18083
token=\$(curl -sf -X POST \$api/api/v5/login -H 'content-type: application/json' -d '{"username":"admin","password":"dashboard-password-1"}' | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
curl -sf -X POST \$api$USERS -H "authorization: Bearer \$token" -H 'content-type: application/json' -d '{"user_id":"by-hand","password":"by-hand-password-1"}'
EOF
accepted() { client mosquitto_pub -u "$1" -P "$2" -t t -m x >/dev/null 2>&1; }
# An earlier station login that was never tidied away is still on the record.
docker exec -u "$(id -u):$(id -g)" wesense-emqx sh -c 'printf "by-hand-was-station\n" >> /opt/emqx/data/station-logins'
docker exec -i wesense-emqx sh -s <<EOF >/dev/null
api=http://127.0.0.1:18083
token=\$(curl -sf -X POST \$api/api/v5/login -H 'content-type: application/json' -d '{"username":"admin","password":"dashboard-password-1"}' | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
curl -sf -X POST \$api$USERS -H "authorization: Bearer \$token" -H 'content-type: application/json' -d '{"user_id":"by-hand-was-station","password":"earlier-password-1"}'
EOF
# Someone holding the old login, reconnecting by itself while the broker restarts.
client mosquitto_sub "${OWNER[@]}" -i holdout -t wesense/test -W 120 >/dev/null 2>&1 &
sleep 5
OLD_OWNER=("${OWNER[@]}")
OWNER=(-u '!new-owner^2!' -P owner-password-1)   # punctuation that is encoded in a URL
export MQTT_USER='!new-owner^2!'
start true
check "after a rename the new login works" 'accepted "!new-owner^2!" owner-password-1'
check "and the old one is refused" '! accepted owner owner-password-1'
check "nobody stays connected with the old one" '! ids | grep -q "username=owner,"'
check "every earlier station login goes" '! accepted by-hand-was-station earlier-password-1'
check "a login added by hand is kept" 'accepted by-hand by-hand-password-1'
OWNER=("${OLD_OWNER[@]}")
export MQTT_USER=owner
start true
check "renaming back removes the other one again" '! accepted "!new-owner^2!" owner-password-1'

start false
check "turned off, the public login is refused" '! client mosquitto_pub "${PUBLIC[@]}" -t wesense/v2/wifi/nz/auk/board_1 -m x >/dev/null 2>&1'
exit $fail
