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
differential=${OPSMARU_COMPOSE_DIFFERENTIAL:-}

here=$(cd "$(dirname "$0")" && pwd)
file="$here/reference/compose.yaml"
config=$(mktemp -d)
trap 'rm -rf "$config"' EXIT
mkdir -p "$config/cli-plugins" "$out"
ln -s "$plugins/docker-compose" "$config/cli-plugins/docker-compose"

export DOCKER_CONFIG="$config"
export DOCKER_HOST="unix://$socket"
unset DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_API_VERSION
if [ "$differential" = isolated ]; then
  unset COMPOSE_PROFILES COMPOSE_ENV_FILES
  export COMPOSE_DISABLE_ENV_FILE=1
  case "${OPSMARU_COMPOSE_LANE:-}" in
    native) : "${OPSMARU_COMPOSE_OWNERSHIP:?Supply the native ownership ledger}" ;;
    nested) ;;
    *) printf '%s\n' 'Choose an explicit nested or native differential lane.' >&2; exit 2 ;;
  esac
fi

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

oneoffs_removed() {
  attempts=0
  while [ "$attempts" -lt 10 ]; do
    found=$("$docker_bin" ps -aq --filter "label=com.docker.compose.project=$project" \
      --filter 'label=com.docker.compose.oneoff=True') || return 1
    [ -n "$found" ] || return 0
    attempts=$((attempts + 1))
    sleep 1
  done
  printf 'left over one-offs:\n%s\n' "$found"
  return 1
}

verify_versions() {
  "$docker_bin" version --format '{{.Server.Version}} {{.Server.APIVersion}}' |
    awk '$0 == "29.10.0 1.57" { found = 1 } END { exit !found }'
}

db_marker() {
  compose exec -T db psql -U postgres -d app -At -v ON_ERROR_STOP=1 -c "$1"
}

replay_clock() {
  clock=$("$docker_bin" info --format '{{.SystemTime}}') || return 1
  node "$here/compare.mjs" daemon-since "$clock" > "$out/replay-since.param" || return 1
  printf '%s\n' "$clock"
}

replay_after_start() {
  since=$(cat "$out/replay-since.param") || return 1
  [ -n "$since" ] || return 1
  control=$(compose --profile differential ps -q egress-control) || return 1
  [ -n "$control" ] || return 1
  ident=$("$docker_bin" inspect "$control" | jq -er --arg project "$project" '
    .[0] | select(.State.Running == true and
                  .Config.Labels["com.docker.compose.project"] == $project and
                  .Config.Labels["com.docker.compose.service"] == "egress-control")
    | .Id | select(test("^[0-9a-f]{64}$"))') || return 1
  filters=$(jq -nc --arg id "$ident" --arg project "com.docker.compose.project=$project" '
    {type:{container:true}, event:{start:true}, container:{($id):true}, label:{($project):true}}
  ') || return 1
  status=0
  curl -q --unix-socket "$socket" --noproxy '*' --fail --silent --no-buffer --max-time 8 \
    --get --data-urlencode "since=$since" --data-urlencode "filters=$filters" \
    http://docker/v1.57/events > "$out/replay-events.jsonl" || status=$?
  case "$status" in
    0|28) ;;
    *) printf 'Replay subscription failed with curl exit %s\n' "$status"; return 1 ;;
  esac
  jq -es --arg id "$ident" '
    length > 0 and all(.[]; .Type == "container" and .Action == "start" and .Actor.ID == $id)
  ' "$out/replay-events.jsonl" >/dev/null || return 1
  printf '%s\n' "$ident"
}

# Probe the same owned endpoint outside both Compose subnets from the
# front-only control and the internal-only cache.
internal_egress() {
  host=${OPSMARU_COMPOSE_EGRESS_HOST:?Supply the isolated egress fixture IP}
  port=${OPSMARU_COMPOSE_EGRESS_PORT:?Supply the isolated egress fixture port}
  token=${OPSMARU_COMPOSE_EGRESS_TOKEN:?Supply the isolated egress fixture token}
  case "$port" in *[!0-9]*|??????*) return 1 ;; esac
  [ "$port" -gt 0 ] && [ "$port" -le 65535 ] || return 1
  case "$token" in *[!a-z0-9]*) return 1 ;; esac
  [ "${#token}" -ge 8 ] && [ "${#token}" -le 24 ] || return 1
  networks=$("$docker_bin" network inspect "${project}_front" "${project}_back") || return 1
  printf '%s\n' "$networks" | node "$here/compare.mjs" egress-endpoint "$host" "$project" || return 1
  for pair in egress-control:front cache:back; do
    service=${pair%:*} network=${pair#*:}
    ident=$(compose --profile differential ps -q "$service") || return 1
    [ -n "$ident" ] || return 1
    "$docker_bin" inspect "$ident" | jq -e --arg project "$project" \
      --arg service "$service" --arg network "${project}_$network" '
        .[0] | .Config.Labels["com.docker.compose.project"] == $project and
        .Config.Labels["com.docker.compose.service"] == $service and
        (.NetworkSettings.Networks | keys) == [$network]' >/dev/null || return 1
  done
  address="http://$host:$port/$token"
  tries=0
  while [ "$tries" -lt 15 ]; do
    response=$(compose --profile differential exec -T egress-control wget -q -T 2 -O - "$address") &&
      [ "$response" = "$token" ] && break
    tries=$((tries + 1))
    sleep 1
  done
  [ "$tries" -lt 15 ] || return 1
  printf '%s\n' 'ordinary control reached external fixture'
  compose exec -T cache sh -ec '
    command -v wget >/dev/null
    if reply=$(wget -S -T 3 -O /dev/null "$1" 2>&1); then
      echo "internal sentinel reachable"
      exit 1
    fi
    case "$reply" in
      *HTTP/*) exit 1 ;;
      *"timed out"*|*"Connection refused"*|*"Network unreachable"*|*"No route to host"*|*"Host is unreachable"*)
        echo "internal sentinel blocked" ;;
      *) printf "%s\n" "$reply"; exit 1 ;;
    esac
  ' sh "$address" || return 1
  response=$(compose --profile differential exec -T egress-control wget -q -T 2 -O - "$address") &&
    [ "$response" = "$token" ]
}

snapshot_image_volumes() {
  cycle=$1
  for service in cache migrate; do
    case "$service" in
      cache) destination=/data ;;
      migrate) destination=/var/lib/postgresql/data ;;
    esac
    container=$(compose ps --all -q "$service") || return 1
    [ -n "$container" ] || return 1
    volumes=$("$docker_bin" inspect "$container" | jq -ec --arg project "$project" \
      --arg service "$service" --arg path "$destination" '
        .[0] | select(.Config.Labels["com.docker.compose.project"] == $project and
                      .Config.Labels["com.docker.compose.service"] == $service)
        | [.Mounts[] | select(.Type == "volume" and .Destination == $path) | .Name]
        | select(length <= 1 and all(.[]; test("^[0-9a-f]{64}$")))') || return 1
    if [ "$volumes" = '[]' ]; then
      [ "$service" != cache ] || return 1
      printf '%s\n' null > "$out/$service-$cycle.json"
      continue
    fi
    volume=$(printf '%s\n' "$volumes" | jq -er '.[0]') || return 1
    identity=$("$docker_bin" volume inspect "$volume" | jq -ec --arg name "$volume" '
      .[0] | select(.Name == $name and .Driver == "local" and (.CreatedAt | type) == "string")
      | {Name, Driver, CreatedAt, Labels, Options}') || return 1
    printf '%s\n' "$identity" > "$out/$service-$cycle.json"
    printf '%s %s\n' "$service" "$volume"
  done
}

down() {
  if [ "$differential" = isolated ]; then
    compose --profile differential --profile tools --profile restarts down --remove-orphans "$@"
  else
    compose --profile tools --profile restarts down --remove-orphans "$@"
  fi
}

remove_owned_orphan() {
  service=$1
  if [ "$(cat "$out/$service-first.json")" = null ]; then
    [ "$(cat "$out/$service-second.json")" = null ]
    return
  fi
  first=$(jq -er .Name "$out/$service-first.json") || return 1
  second=$(jq -er .Name "$out/$service-second.json") || return 1
  [ "$first" != "$second" ] || return 1
  all_volumes=$("$docker_bin" volume ls -q) || return 1
  if printf '%s\n' "$all_volumes" | grep -Fxq "$second"; then
    printf 'the second %s volume survived down -v: %s\n' "$service" "$second"
    return 1
  fi
  if ! printf '%s\n' "$all_volumes" | grep -Fxq "$first"; then
    printf 'the first %s volume did not survive down: %s\n' "$service" "$first"
    return 1
  fi
  printf '%s\n' "$service: ordinary down retained first volume; down -v removed second volume"

  current=$("$docker_bin" volume inspect "$first" | jq -ec '
    .[0] | {Name, Driver, CreatedAt, Labels, Options}') || return 1
  captured=$(cat "$out/$service-first.json") || return 1
  [ "$current" = "$captured" ] || return 1
  attachments=$("$docker_bin" ps --all -q --filter "volume=$first") || return 1
  [ -z "$attachments" ] || return 1

  if [ "$OPSMARU_COMPOSE_LANE" = native ]; then
    jq -es --arg project "$project" --arg service "$service" \
      --arg name "$first" --argjson expected "$captured" '
      any(.[]; .verified == true and .kind == "containers" and
        .labels["com.docker.compose.project"] == $project and
        .labels["com.docker.compose.service"] == $service and
        any(.mounts[]?; .name == $name and .created == $expected.CreatedAt and .anonymous == true))
    ' "$OPSMARU_COMPOSE_OWNERSHIP" >/dev/null || return 1
  fi

  "$docker_bin" volume rm "$first" >/dev/null || return 1
  all_volumes=$("$docker_bin" volume ls -q) || return 1
  ! printf '%s\n' "$all_volumes" | grep -Fxq "$first"
}

: > "$out/steps.tsv"

if [ "$differential" = isolated ]; then
  run engine-version 0 -- verify_versions
  run fresh-project 0 -- leftovers
  [ "$failures" -eq 0 ] || exit 1
fi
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
if [ "$differential" = isolated ]; then
  run replay-clock 0 -- replay_clock
  run egress-control 0 -- compose --profile differential up -d --no-deps egress-control
  run replay-since 0 -- replay_after_start
  run internal-egress 0 -- internal_egress
else
  run internal-egress any -- compose exec -T cache sh -c 'wget -q -T 3 -O /dev/null http://192.0.2.1/ && echo reachable || echo unreachable'
fi
printed
run http-web 0 -- compose exec -T worker wget -q -O - http://www/
printed
run mounts-web 0 -- compose exec -T web sh -c 'grep -E " /run/cache | /dev/shm " /proc/mounts'
printed
run mounts-db 0 -- compose exec -T db sh -c '
  grep -E " /var/lib/postgresql/data | /dev/shm " /proc/mounts &&
    stat -f -c "shm-statfs %t %S %b" /dev/shm
'
printed
run logs 0 -- compose logs --no-color --timestamps --tail 5
printed
if [ "$differential" = isolated ]; then
  run named-volume-seed 0 -- db_marker "insert into visits values ('2026-12-05 00:00:00+00')"
fi
run exec-stdin 0 -- sh -c "printf 'from stdin\n' | \"$docker_bin\" compose -f \"$file\" -p \"$project\" exec -T web cat"
printed
run run-oneoff 0 -- compose --profile tools run --rm -T tools sh -c 'getent hosts db; echo one-off'
printed
run run-tty 0 -- run_tty
if [ "$differential" = isolated ]; then
  run oneoff-cleanup 0 -- oneoffs_removed
fi
run restart 0 -- compose restart web
run pause 0 -- compose pause cache
run unpause 0 -- compose unpause cache
run stop 0 -- compose stop worker
run start 0 -- compose start worker
run kill 0 -- compose kill -s KILL cache
run flaky-up 0 -- compose --profile restarts up -d flaky
run flaky-settle 0 -- sleep 8
run flaky-inspect 0 -- sh -c "\"$docker_bin\" inspect --format '{{.State.Status}} {{.State.ExitCode}} {{.RestartCount}}' \$(\"$docker_bin\" compose -f \"$file\" -p \"$project\" --profile restarts ps -aq flaky)"
if [ "$differential" = isolated ]; then
  run image-volumes-first 0 -- snapshot_image_volumes first
fi
run down 0 -- down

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
  if [ "$differential" = isolated ]; then
    db_marker "select count(*) from visits where at = '2026-12-05 00:00:00+00'" \
      > "$out/.named-volume-marker" 2>&1
  fi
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

if [ "$differential" = isolated ]; then
  run named-volume-persisted 0 -- cat "$out/.named-volume-marker"
  run image-volumes-second 0 -- snapshot_image_volumes second
fi
run down-volumes 0 -- down -v
if [ "$differential" = isolated ]; then
  run cache-volume-lifecycle 0 -- remove_owned_orphan cache
  run migrate-volume-lifecycle 0 -- remove_owned_orphan migrate
fi
run leftovers 0 -- leftovers

printf '%s failures\n' "$failures"
[ "$failures" -eq 0 ]
