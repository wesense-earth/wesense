#!/bin/bash
# Owner logins against a real broker: boards speak only as themselves, owners command only their own.
set -u
cd "$(dirname "$0")/../.."
DIR=$(mktemp -d)
export DATA_DIR="$DIR" COMPOSE_PROJECT_NAME=wesense-owner-test
sed 's/=CHANGEME/=test-only-password1/' .env.sample > "$DIR/env"
cat >> "$DIR/env" <<EOF
COMPOSE_PROFILES=guardian
MQTT_USER=operator
MQTT_PASSWORD=operator-password-1
EMQX_DASHBOARD_PASSWORD=dashboard-password-1
MQTT_PUBLIC_SENSORS=true
MQTT_OWNER_LOGINS=true
PUID=$(id -u)
PGID=$(id -g)
PORT_MQTT=21883
PORT_MQTT_TLS=28883
PORT_MQTT_WSS=28084
PORT_CLICKHOUSE_HTTP=28123
PORT_CLICKHOUSE_NATIVE=29000
EOF
compose() { docker compose --env-file "$DIR/env" -f docker-compose.yml "$@"; }
trap 'compose down -v >/dev/null 2>&1' EXIT

client() {
  local tool=$1; shift
  local net; net=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{end}}' wesense-emqx)
  docker run --rm -i --network "$net" eclipse-mosquitto:2 "$tool" -h wesense-emqx "$@"
}
fail=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
hex() { openssl dgst -sha256 "$@" | awk '{print $NF}'; }
oid() { printf owner-id | hex -hmac "$1" | cut -c1-16; }
board_password() { printf 'board:%s' "$2" | hex -hmac "$1"; }

KEY=owner-key-one-owner-key-one-0001 OTHER=owner-key-two-owner-key-two-0002
MAC=b8f862d9201c DEV=office_1c20d962f8b8          # a new board
OLD=48ca43daedf0 OLDDEV=bedroom_f0edda43ca48      # one already on the map
TOPIC=wesense/v2/wifi/nz/auk/$DEV
BOARD=(-u "own-$(oid $KEY)-$MAC" -P "$(board_password $KEY $MAC)")
OLDBOARD=(-u "own-$(oid $KEY)-$OLD" -P "$(board_password $KEY $OLD)")
OWNER=(-u "owner-$(oid $KEY)" -P "$KEY")
STRANGER=(-u "owner-$(oid $OTHER)" -P "$OTHER")
OPERATOR=(-u operator -P operator-password-1)
PUBLIC=(-u public-sensor -P wesense-public)

compose up -d --no-deps clickhouse claims emqx >/dev/null 2>&1 || { echo "FAIL  the services did not start"; exit 1; }
for _ in $(seq 1 90); do
  client mosquitto_pub "${OPERATOR[@]}" -t t -m x >/dev/null 2>&1 \
    && docker exec wesense-clickhouse clickhouse-client -q "SELECT count() FROM wesense.sensor_readings" >/dev/null 2>&1 && break
  sleep 3
done
sleep 10
docker exec wesense-clickhouse clickhouse-client -q "INSERT INTO wesense.sensor_readings (timestamp, device_id, reading_type, value) VALUES (now(), 'wesense_0000$OLD', 'temperature', 20)"

listen() {   # listen <file> <seconds> <topic> <login options…>
  local file=$1 seconds=$2 topic=$3; shift 3
  client mosquitto_sub "$@" -t "$topic" -v -W "$seconds" > "$file" 2>/dev/null &
}

listen "$DIR/all" 25 'wesense/#' "${OPERATOR[@]}"
listen "$DIR/board" 25 "$TOPIC/command/system/+" "${BOARD[@]}"
sleep 6
client mosquitto_pub "${BOARD[@]}" -t $TOPIC -m own-reading
client mosquitto_pub "${BOARD[@]}" -t wesense/v2/wifi/nz/auk/$OLDDEV -m board-as-another
client mosquitto_pub "${OWNER[@]}" -t $TOPIC/command/system/status -m owner-command
client mosquitto_pub "${STRANGER[@]}" -t $TOPIC/command/system/status -m stranger-command
client mosquitto_pub "${PUBLIC[@]}" -t $TOPIC -m public-as-claimed
client mosquitto_pub "${PUBLIC[@]}" -t wesense/v2/wifi/nz/auk/shed_010203040506 -m public-reading
wait
check "a board claims itself and sends readings" 'grep -q own-reading "$DIR/all"'
check "it cannot send as another board" '! grep -q board-as-another "$DIR/all"'
check "its owner can command it" 'grep -q owner-command "$DIR/board"'
check "a stranger cannot" '! grep -q stranger-command "$DIR/all"'
check "the public login cannot speak for a claimed board" '! grep -q public-as-claimed "$DIR/all"'
check "it can still for an unclaimed one" 'grep -q public-reading "$DIR/all"'

# The board's announcement is kept, and only its owner reads it.
client mosquitto_pub "${BOARD[@]}" -t wesense/own/$(oid $KEY)/$MAC -r -m hello-from-board
listen "$DIR/mine" 4 "wesense/own/$(oid $KEY)/+" "${OWNER[@]}"
listen "$DIR/theirs" 4 "wesense/own/$(oid $KEY)/+" "${STRANGER[@]}"
wait
check "the owner finds their board" 'grep -q hello-from-board "$DIR/mine"'
check "a stranger does not" '! grep -q hello-from-board "$DIR/theirs"'
subscribe_refused=$(client mosquitto_sub "${STRANGER[@]}" -V 5 -d -t "$TOPIC/status/#" -W 3 2>&1 | grep -ci 'not authorized\|denied\|135')
check "a refused subscription is reported to the client" '[ "$subscribe_refused" -gt 0 ]'

client mosquitto_pub "${OLDBOARD[@]}" -t t -m x >/dev/null 2>&1; refused=$?
check "a board already on the map is not claimed" '[ $refused != 0 ]'
compose exec -T claims python /app/claims.py approve $OLD
check "until the operator approves it" 'client mosquitto_pub "${OLDBOARD[@]}" -t wesense/v2/wifi/nz/auk/$OLDDEV -m x >/dev/null 2>&1'
check "a wrong password is refused" '! client mosquitto_pub -u "own-$(oid $KEY)-$MAC" -P wrong -t $TOPIC -m x >/dev/null 2>&1'

check "a connection with no login is refused" '! client mosquitto_pub -t $TOPIC -m x >/dev/null 2>&1'

# An owner gives a board up, and the next owner needs nobody's approval.
RELEASE=wesense/own/$(oid $KEY)/$OLD/release
NEXT=(-u "own-$(oid $OTHER)-$OLD" -P "$(board_password $OTHER $OLD)")
client mosquitto_pub "${STRANGER[@]}" -t $RELEASE -m x >/dev/null 2>&1
check "a stranger cannot release a board" '! client mosquitto_pub "${NEXT[@]}" -t wesense/v2/wifi/nz/auk/$OLDDEV -m x >/dev/null 2>&1'
client mosquitto_pub "${OWNER[@]}" -t $RELEASE -m x >/dev/null 2>&1
check "its owner can, and the next owner takes it" 'client mosquitto_pub "${NEXT[@]}" -t wesense/v2/wifi/nz/auk/$OLDDEV -m x >/dev/null 2>&1'

compose stop claims >/dev/null 2>&1   # first: stopping takes long enough to outlast the listener
listen "$DIR/down" 15 'wesense/#' "${OPERATOR[@]}"
sleep 4
client mosquitto_pub "${OWNER[@]}" -t $TOPIC/command/system/restart -m after-the-service-stopped >/dev/null 2>&1
client mosquitto_pub "${PUBLIC[@]}" -t wesense/v2/wifi/nz/auk/shed_0a0b0c0d0e0f -m public-after-stop >/dev/null 2>&1
client mosquitto_pub "${OPERATOR[@]}" -t wesense/test -m operator-still-works
wait
check "nor can the public login publish" '! grep -q public-after-stop "$DIR/down"'
check "with the service stopped, an owner login can do nothing" '! grep -q after-the-service-stopped "$DIR/down"'
check "and other logins carry on" 'grep -q operator-still-works "$DIR/down"'
exit $fail
