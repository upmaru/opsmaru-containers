#!/bin/sh
# Run the pinned reference workflow serially over a passive nested socket
# and an ownership-observed native socket. --dry-run is entirely offline.
set -eu
umask 077

die() { printf '%s\n' "$*" >&2; exit 2; }

[ "${OPSMARU_DOCKER_ACCEPTANCE:-}" = isolated ] &&
  [ "${OPSMARU_COMPOSE_DIFFERENTIAL:-}" = isolated ] ||
  die "Opt in to both isolated Docker acceptance and the Compose differential."

here=$(cd "$(dirname "$0")" && pwd)
directory=${OPSMARU_LISTENER_DIR:?Supply the disposable listener directory}
out=${OPSMARU_COMPOSE_OUT:?Supply a new private output directory}
nonce=${OPSMARU_COMPOSE_NONCE:?Supply an unused lowercase letters/digits nonce}
cli=${OPSMARU_DOCKER_CLI:?Supply the pinned Docker CLI}
plugins=${OPSMARU_DOCKER_PLUGIN_DIR:?Supply the pinned Compose plugin directory}

case "$nonce" in *[!a-z0-9]*) die "Invalid Compose project nonce" ;; esac
[ "${#nonce}" -ge 8 ] && [ "${#nonce}" -le 24 ] || die "Invalid Compose project nonce length"
for path in "$directory" "$out" "$cli" "$plugins"; do
  case "$path" in /*) ;; *) die "Use absolute fixture paths" ;; esac
done

nested_project="ocref-n-$nonce"
native_project="ocref-i-$nonce"
ownership="$directory/compose-ownership.jsonl"
manifest="$directory/compose-differential.json"

if [ "${1:-}" = --dry-run ] && [ "$#" -eq 1 ]; then
  printf '%s\n' \
    "nested $nested_project $directory/nested.sock $out/nested" \
    "native $native_project $directory/native.sock $out/native" \
    "ownership $ownership" \
    "comparison $out/comparison.json"
  exit 0
fi
[ "$#" -eq 0 ] || die "Usage: differential.sh [--dry-run]"

: "${OPSMARU_COMPOSE_EGRESS_HOST:?Supply the disposable egress fixture IP}"
: "${OPSMARU_COMPOSE_EGRESS_PORT:?Supply the disposable egress fixture port}"
: "${OPSMARU_COMPOSE_EGRESS_TOKEN:?Supply the disposable egress fixture token}"
command -v curl >/dev/null || die "curl is required for the bounded replay probe"
[ -x "$cli" ] && [ -x "$plugins/docker-compose" ] || die "Missing pinned Docker or Compose executable"
node "$here/compare.mjs" preflight "$directory" "$nested_project" "$native_project"
mkdir -m 700 "$out" || die "The differential requires a fresh output directory"

proxy_paths=$(mktemp -d "${TMPDIR:-/tmp}/ocd.XXXXXX")
proxy_pid=
finish() {
  if [ -n "$proxy_pid" ]; then
    kill "$proxy_pid" 2>/dev/null || :
    wait "$proxy_pid" 2>/dev/null || :
  fi
  rm -f "$proxy_paths/nested.sock" "$proxy_paths/native.sock"
  rmdir "$proxy_paths" 2>/dev/null || :
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

lane() {
  name=$1 project=$2
  upstream="$directory/$name.sock"
  socket="$proxy_paths/$name.sock"
  destination="$out/$name"
  mkdir -m 700 "$destination"
  OPSMARU_RECORD_SOCKET="$socket" OPSMARU_RECORD_UPSTREAM="$upstream" \
    OPSMARU_RECORD_OUT="$destination/requests.jsonl" node "$here/record.mjs" \
    >"$destination/record.log" 2>&1 &
  proxy_pid=$!
  tries=0
  while [ ! -S "$socket" ] && kill -0 "$proxy_pid" 2>/dev/null && [ "$tries" -lt 10 ]; do
    tries=$((tries + 1))
    sleep 1
  done
  [ -S "$socket" ] || die "Recorder did not start for $name"

  result=0
  OPSMARU_COMPOSE_SOCKET="$socket" OPSMARU_COMPOSE_PROJECT="$project" \
    OPSMARU_COMPOSE_OUT="$destination" OPSMARU_COMPOSE_LANE="$name" \
    OPSMARU_COMPOSE_OWNERSHIP="$ownership" sh "$here/workflow.sh" || result=$?

  kill "$proxy_pid" 2>/dev/null || :
  wait "$proxy_pid" 2>/dev/null || :
  proxy_pid=
  return "$result"
}

lane nested "$nested_project"
lane native "$native_project"
node "$here/compare.mjs" verify "$out" "$manifest" "$ownership" "$nested_project" "$native_project"
