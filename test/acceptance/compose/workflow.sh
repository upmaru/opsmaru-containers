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

# Task 1.2 records what this Compose sends, so a different one must not run.
cli_version=$("$docker_bin" --version) || exit 1
case "$cli_version" in
  *' 29.10.0,'*) ;;
  *) printf 'Docker CLI 29.10.0 is required, got: %s\n' "$cli_version" >&2; exit 1 ;;
esac
compose_version=$("$docker_bin" compose version --short) || exit 1
if [ "${compose_version#v}" != 5.8.0 ]; then
  printf 'Compose 5.8.0 is required, got: %s\n' "$compose_version" >&2
  exit 1
fi

failures=0
step=0

compose() {
  "$docker_bin" compose -f "$file" -p "$project" "$@"
}

# run NAME EXPECTED -- COMMAND...: record output and exit code, and count a
# mismatch with EXPECTED ("any" accepts every code, for steps that only
# record what they see).
run() {
  name=$1 expected=$2
  shift 3
  step=$((step + 1))
  log="$out/$(printf '%02d' "$step")-$name.log"
  "$@" > "$log" 2>&1 < /dev/null
  record "$name" "$expected" $?
}

# record NAME EXPECTED CODE: the bookkeeping of run, for steps run by hand.
# EXPECTED is a space-separated list of codes, "any", or "never".
record() {
  printf '%s\t%s\n' "$1" "$3" >> "$out/steps.tsv"
  case " $2 " in
    *' any '*|*" $3 "*) printf 'ok   %s: exit %s\n' "$1" "$3" ;;
    *)
      failures=$((failures + 1))
      printf 'FAIL %s: exit %s, expected %s (%s)\n' "$1" "$3" "$2" "$log"
      ;;
  esac
}

# printed: fail the last run step if its log is empty. An exit code alone
# passes a step whose output was lost on the way back.
printed() {
  if [ ! -s "$log" ]; then
    failures=$((failures + 1))
    printf 'FAIL %s: no output (%s)\n' "$name" "$log"
  fi
}

# A one-off run on a terminal. util-linux script needs -c for the command and
# -e for its exit code; the BSD script takes the command as arguments and
# returns its exit code. Stdin stays open until script exits, so the
# terminal never sees an end of input before the shell reads its line. The
# output must show the shell ran the line: tty-42 is not in the input.
run_tty() {
  done_file="$out/.tty-done"
  rm -f "$done_file"
  output=$(
    {
      printf 'echo tty-$((6 * 7)); exit\n'
      waited=0
      while [ ! -e "$done_file" ] && [ $waited -lt 300 ]; do
        sleep 1
        waited=$((waited + 1))
      done
    } | {
      if script -V > /dev/null 2>&1; then
        script -qec "\"$docker_bin\" compose -f \"$file\" -p \"$project\" --profile tools run --rm tools" /dev/null
      else
        script -q /dev/null "$docker_bin" compose -f "$file" -p "$project" --profile tools run --rm tools
      fi
      code=$?
      : > "$done_file"
      exit "$code"
    } 2>&1
  )
  code=$?
  rm -f "$done_file"
  printf '%s\n' "$output"
  [ "$code" -eq 0 ] || return "$code"
  case "$output" in
    *tty-42*) ;;
    *) printf '%s\n' 'the shell did not answer on the terminal'; return 1 ;;
  esac
}

# Nothing of the project may remain after down -v.
leftovers() {
  label="label=com.docker.compose.project=$project"
  found=$(
    "$docker_bin" ps -aq --filter "$label" &&
      "$docker_bin" network ls -q --filter "$label" &&
      "$docker_bin" volume ls -q --filter "$label"
  ) || return 1
  if [ -n "$found" ]; then
    printf 'left over:\n%s\n' "$found"
    return 1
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
printed
run dns-web 0 -- compose exec -T web sh -c 'getent hosts db upstream.reference.test host.docker.internal; cat /etc/resolv.conf'
printed
run internal-egress any -- compose exec -T cache sh -c 'wget -q -T 3 -O /dev/null http://192.0.2.1/ && echo reachable || echo unreachable'
printed
run http-web 0 -- compose exec -T worker wget -q -O - http://www/
printed
run mounts-web 0 -- compose exec -T web sh -c 'grep -E " /run/cache | /dev/shm " /proc/mounts'
printed
run mounts-db 0 -- compose exec -T db sh -c 'grep -E " /var/lib/postgresql/data | /dev/shm " /proc/mounts'
printed
run logs 0 -- compose logs --no-color --timestamps --tail 5
printed
run exec-stdin 0 -- sh -c "printf 'from stdin\n' | \"$docker_bin\" compose -f \"$file\" -p \"$project\" exec -T web cat"
printed
run run-oneoff 0 -- compose --profile tools run --rm -T tools sh -c 'getent hosts db; echo one-off'
printed
run run-tty 0 -- run_tty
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
# with SIGINT once the worker runs, as a terminal user does. Compose exits 0
# or 130 after an interrupt; an `up` that ends before it, or a worker that
# never runs, is a failure.
step=$((step + 1))
log="$out/$(printf '%02d' "$step")-up-attached.log"
# Exec the CLI so that $! is its process: a backgrounded function or subshell
# ignores SIGINT, and the interrupt would never reach Compose.
(exec "$docker_bin" compose -f "$file" -p "$project" up --no-color > "$log" 2>&1 < /dev/null) &
pid=$!
tries=0
ready=no
while kill -0 "$pid" 2> /dev/null && [ $tries -lt 90 ]; do
  if compose ps --status running --services 2>/dev/null | grep -q worker; then
    ready=yes
    break
  fi
  sleep 2
  tries=$((tries + 1))
done
if [ "$ready" = yes ]; then
  sleep 5
  kill -INT "$pid" 2> /dev/null
  wait "$pid"
  record up-attached '0 130' $?
else
  kill -INT "$pid" 2> /dev/null
  wait "$pid"
  code=$?
  printf 'up ended, or the worker was not running after %s tries\n' "$tries" >> "$log"
  record up-attached never "$code"
fi

run down-volumes 0 -- compose --profile tools --profile restarts down -v --remove-orphans
run leftovers 0 -- leftovers

printf '%s failures\n' "$failures"
[ "$failures" -eq 0 ]
