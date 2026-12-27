#!/bin/bash
# Fails unless every service comes up healthy, stays up, has every database migration and serves the map.
set -u

deadline=$((SECONDS + 600))
while :; do
  bad=""; waiting=""
  for id in $(docker compose ps -a -q); do
    name=$(docker inspect -f '{{.Name}}' "$id" | sed 's|^/||')
    state=$(docker inspect -f '{{.State.Status}}' "$id")
    health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$id")
    code=$(docker inspect -f '{{.State.ExitCode}}' "$id")
    case "$state:$health" in
      running:healthy|running:none) ;;
      running:starting) waiting="$waiting $name";;
      exited:*) [ "$code" = "0" ] || bad="$bad $name(exit $code)";;
      *) bad="$bad $name($state/$health)";;
    esac
  done
  [ -n "$bad" ] && { echo "Unhealthy:$bad"; exit 1; }
  [ -z "$waiting" ] && break
  [ $SECONDS -ge $deadline ] && { echo "Timed out waiting for:$waiting"; exit 1; }
  echo "Waiting for:$waiting"; sleep 10
done
echo "All services healthy. Watching for a minute for restart loops."

sleep 60
fail=0
for id in $(docker compose ps -q); do
  name=$(docker inspect -f '{{.Name}}' "$id")
  restarts=$(docker inspect -f '{{.RestartCount}}' "$id")
  state=$(docker inspect -f '{{.State.Status}}' "$id")
  echo "$name state=$state restarts=$restarts"
  if [ "$restarts" != "0" ] || [ "$state" != "running" ]; then fail=1; fi
done
[ "$fail" = 0 ] || exit 1

want=$(ls clickhouse/migrations/*.sql | wc -l)
for i in $(seq 1 30); do
  got=$(docker exec wesense-clickhouse clickhouse-client -q "SELECT count(DISTINCT version) FROM wesense.schema_migrations")
  [ "$got" = "$want" ] && break
  [ "$i" = 30 ] && { echo "Only $got of $want migrations applied"; docker logs wesense-clickhouse 2>&1 | grep -E "migrate|Code:" | head -20; exit 1; }
  sleep 2
done
echo "$got of $want migrations applied"

curl -fsS --retry 10 --retry-delay 3 --retry-connrefused -o /dev/null -w "respiro HTTP %{http_code}\n" http://localhost:3001/
