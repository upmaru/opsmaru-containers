#!/bin/sh
# Compose workflow over the reference project (add-native-compose task 1).
#
# Runs the pinned Compose against one Docker socket: up with --wait and
# attached, ps, logs, exec, run, port, restart, stop, kill, pause, the
# restart-policy service, down and down -v. Each step's exit code and output
# go to OPSMARU_COMPOSE_OUT. Task 1.2 points it at the recording proxy in
# front of a nested-only listener; task 9.1 runs it against both listeners.
#
# Run it only against an isolated engine with disposable fixtures:
#
#   OPSMARU_DOCKER_ACCEPTANCE=isolated \
#   OPSMARU_DOCKER_CLI=/absolute/docker \
#   OPSMARU_DOCKER_PLUGIN_DIR=/absolute/cli-plugins \
#   OPSMARU_COMPOSE_SOCKET=/absolute/record.sock \
#   OPSMARU_COMPOSE_PROJECT=ocref-nested \
#   OPSMARU_COMPOSE_OUT=/absolute/out/dir \
#   sh test/acceptance/compose/workflow.sh
set -u

if [ "${OPSMARU_DOCKER_ACCEPTANCE:-}" != isolated ]; then
  printf '%s\n' 'Opt in with OPSMARU_DOCKER_ACCEPTANCE=isolated for a disposable engine.' >&2
  exit 2
fi

docker_bin=${OPSMARU_DOCKER_CLI:?Supply the pinned Docker CLI executable}
plugins=${OPSMARU_DOCKER_PLUGIN_DIR:?Supply the pinned Docker plugin directory}
socket=${OPSMARU_COMPOSE_SOCKET:?Supply the Docker Unix socket}
project=${OPSMARU_COMPOSE_PROJECT:?Supply a disposable Compose project name}
out=${OPSMARU_COMPOSE_OUT:?Supply an output directory}

here=$(cd "$(dirname "$0")" && pwd)
file="$here/reference/compose.yaml"
config=$(mktemp -d)
trap 'rm -rf "$config"' EXIT
mkdir -p "$config/cli-plugins" "$out"
ln -s "$plugins/docker-compose" "$config/cli-plugins/docker-compose"

export DOCKER_CONFIG="$config"
export DOCKER_HOST="unix://$socket"
unset DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH

failures=0
step=0

compose() {
  "$docker_bin" compose -f "$file" -p "$project" "$@"
}

# run NAME EXPECTED -- COMMAND...: record output and exit code, and count a
# mismatch with EXPECTED ("any" accepts every code).
run() {
  name=$1 expected=$2
  shift 3
  step=$((step + 1))
  log="$out/$(printf '%02d' "$step")-$name.log"
  "$@" > "$log" 2>&1 < /dev/null
  code=$?
  printf '%s\t%s\n' "$name" "$code" >> "$out/steps.tsv"
  if [ "$expected" != any ] && [ "$code" != "$expected" ]; then
    failures=$((failures + 1))
    printf 'FAIL %s: exit %s, expected %s (%s)\n' "$name" "$code" "$expected" "$log"
  else
    printf 'ok   %s: exit %s\n' "$name" "$code"
  fi
}

: > "$out/steps.tsv"

run pull 0 -- compose pull --quiet
run up-wait 0 -- compose up -d --wait --wait-timeout 180
run ps 0 -- compose ps --all --format json
run port-web 0 -- compose port web 80
run port-worker-1 0 -- compose port --index 1 worker 8000
run port-worker-2 0 -- compose port --index 2 worker 8000
run port-worker-udp 0 -- compose port --index 1 --protocol udp worker 9000
run dns-worker 0 -- compose exec -T worker getent hosts db cache www web worker
run dns-web 0 -- compose exec -T web sh -c 'getent hosts db upstream.reference.test host.docker.internal; cat /etc/resolv.conf'
run internal-egress any -- compose exec -T cache sh -c 'wget -q -T 3 -O /dev/null http://192.0.2.1/ && echo reachable || echo unreachable'
run http-web 0 -- compose exec -T worker wget -q -O - http://www/
run mounts-web 0 -- compose exec -T web sh -c 'grep -E " /run/cache | /dev/shm " /proc/mounts'
run mounts-db 0 -- compose exec -T db sh -c 'grep -E " /var/lib/postgresql/data | /dev/shm " /proc/mounts'
run logs 0 -- compose logs --no-color --timestamps --tail 5
run exec-stdin 0 -- sh -c "printf 'from stdin\n' | \"$docker_bin\" compose -f \"$file\" -p \"$project\" exec -T web cat"
run run-oneoff 0 -- compose --profile tools run --rm -T tools sh -c 'getent hosts db; echo one-off'
run run-tty any -- sh -c "printf 'echo tty-ok; exit\n' | script -q /dev/null \"$docker_bin\" compose -f \"$file\" -p \"$project\" --profile tools run --rm tools"
run restart 0 -- compose restart web
run pause 0 -- compose pause cache
run unpause 0 -- compose unpause cache
run stop 0 -- compose stop worker
run start 0 -- compose start worker
run kill 0 -- compose kill -s KILL cache
run flaky-up 0 -- compose --profile restarts up -d flaky
run flaky-settle 0 -- sleep 8
run flaky-inspect 0 -- sh -c "\"$docker_bin\" inspect --format '{{.State.Status}} {{.State.ExitCode}} {{.RestartCount}}' \$(\"$docker_bin\" compose -f \"$file\" -p \"$project\" --profile restarts ps -aq flaky)"
run down 0 -- compose --profile tools --profile restarts down --remove-orphans

# An attached `up` subscribes to events and attaches to each service; stop it
# with SIGINT once it is healthy, as a terminal user does.
step=$((step + 1))
log="$out/$(printf '%02d' "$step")-up-attached.log"
compose up --no-color > "$log" 2>&1 < /dev/null &
pid=$!
tries=0
until compose ps --status running --services 2>/dev/null | grep -q worker || [ $tries -ge 90 ]; do
  sleep 2
  tries=$((tries + 1))
done
sleep 5
kill -INT "$pid"
wait "$pid"
printf '%s\t%s\n' up-attached $? >> "$out/steps.tsv"
printf 'ok   up-attached: stopped\n'

run down-volumes 0 -- compose --profile tools --profile restarts down -v --remove-orphans
run leftovers 0 -- sh -c "\"$docker_bin\" ps -aq --filter label=com.docker.compose.project=$project; \"$docker_bin\" network ls -q --filter label=com.docker.compose.project=$project; \"$docker_bin\" volume ls -q --filter label=com.docker.compose.project=$project"

printf '%s failures\n' "$failures"
[ "$failures" -eq 0 ]
