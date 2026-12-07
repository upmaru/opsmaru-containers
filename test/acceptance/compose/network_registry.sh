#!/bin/sh
# Task 2.3 registry lifecycle over the isolated listener's native Docker socket.
set -eu
umask 077

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

[ "${OPSMARU_NATIVE_ACCEPTANCE:-}" = isolated ] &&
  [ "${OPSMARU_NATIVE_NETWORK_REGISTRY:-}" = isolated ] ||
  fail 'Set OPSMARU_NATIVE_ACCEPTANCE and OPSMARU_NATIVE_NETWORK_REGISTRY to isolated.'

listener=${OPSMARU_LISTENER_DIR:?Supply the private acceptance listener directory}
out=${OPSMARU_COMPOSE_OUT:?Supply a fresh output directory}
subnet=${OPSMARU_COMPOSE_SUBNET:?Supply an unused IPv4 subnet in the disposable appliance}
gateway=${OPSMARU_COMPOSE_GATEWAY:?Supply the IPv4 gateway for that subnet}
socket=$listener/native.sock

case "$listener" in /*) ;; *) fail 'Listener directory must be absolute.' ;; esac
case "$out" in /*) ;; *) fail 'Output directory must be absolute.' ;; esac
[ -d "$listener" ] && [ ! -L "$listener" ] && [ -S "$socket" ] && [ ! -L "$socket" ] ||
  fail 'Expected the isolated listener directory and its native.sock.'

owner_mode() {
  if metadata=$(stat -f '%u:%Lp' "$1" 2>/dev/null); then
    printf '%s\n' "$metadata"
  else
    stat -c '%u:%a' "$1"
  fi
}

uid=$(id -u)
[ "$(owner_mode "$listener")" = "$uid:700" ] && [ "$(owner_mode "$socket")" = "$uid:600" ] ||
  fail 'The current user must own the listener directory (0700) and socket (0600).'

ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
cidr='^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'
jq -en --arg subnet "$subnet" --arg gateway "$gateway" --arg ip "$ipv4" --arg cidr "$cidr" \
  '($subnet | test($cidr)) and ($gateway | test($ip))' >/dev/null ||
  fail 'Expected an IPv4 CIDR and gateway.'

mkdir "$out" || fail 'Use a new output directory so previous evidence is preserved.'
nonce=$(od -An -N6 -tx1 /dev/urandom | tr -d '[:space:]')
project=ocregistry-$nonce
label=com.docker.compose.project
api=
http_status=
: > "$out/owned.ids"
: > "$out/pending-create"

request() {
  method=$1 route=$2 result=$3
  shift 3
  curl_exit=0
  http_status=$(curl -q --silent --show-error --noproxy '*' --max-time 65 \
    --unix-socket "$socket" --request "$method" --output "$out/$result.json" \
    --write-out '%{http_code}' "http://localhost$route" "$@") || curl_exit=$?
  printf '%s\t%s\t%s\t%s\n' "$method" "$route" "${http_status:-000}" "$curl_exit" >> "$out/steps.tsv"
  [ "$curl_exit" -eq 0 ]
}

owned() {
  jq -e --arg id "$1" --arg name "$2" --arg label "$label" --arg project "$project" \
    '.Id == $id and .Name == $name and .Labels == {($label): $project}' "$3" >/dev/null
}

inventory() {
  jq -eS 'if type == "array" then sort_by(.Id) else error("expected network inventory") end' "$1"
}

finish() {
  result_status=$1
  trap - EXIT
  set +e

  if [ -s "$out/pending-create" ]; then
    printf 'Create outcome unconfirmed for %s. Inspect the isolated registry and retained evidence.\n' \
      "$(cat "$out/pending-create")" >&2
    result_status=1
  fi

  while read -r owned_id owned_name; do
    exact="/v$api/networks/$owned_id"
    if request GET "$exact" "$owned_name-before-delete" && [ "$http_status" = 200 ] &&
      owned "$owned_id" "$owned_name" "$out/$owned_name-before-delete.json"; then
      if request DELETE "$exact" "$owned_name-delete" && [ "$http_status" = 204 ] &&
        request GET "$exact" "$owned_name-after-delete" && [ "$http_status" = 404 ]; then
        continue
      fi
      printf 'Removal unconfirmed for %s (%s). Inspect the isolated registry.\n' "$owned_name" "$owned_id" >&2
    else
      printf 'Ownership unconfirmed for %s (%s). Its deletion was skipped.\n' "$owned_name" "$owned_id" >&2
    fi
    result_status=1
  done < "$out/owned.ids"

  if [ -s "$out/baseline.json" ]; then
    if ! { request GET "/v$api/networks" after && [ "$http_status" = 200 ] &&
      inventory "$out/after.json" > "$out/final.json" && cmp -s "$out/baseline.json" "$out/final.json"; }; then
      printf 'Final Docker network inventory differs from baseline or could not be verified.\n' >&2
      result_status=1
    fi
  fi

  if [ "$result_status" -eq 0 ]; then
    printf 'Native network lifecycle passed. Evidence in %s\n' "$out"
  fi
  exit "$result_status"
}

create_network() {
  network_name=$1
  internal=$2
  jq -n --arg name "$network_name" --arg label "$label" --arg project "$project" \
    --arg subnet "$subnet" --arg gateway "$gateway" --argjson internal "$internal" '
    {Name: $name, Driver: "bridge", Internal: $internal, Labels: {($label): $project}} +
    if $internal then {IPAM: {Driver: "default", Config: [{Subnet: $subnet, Gateway: $gateway}]}} else {} end
  ' > "$out/$network_name-create-request.json"
  printf '%s\n' "$network_name" > "$out/pending-create"
  request POST "/v$api/networks/create" "$network_name-create" \
    --header 'Content-Type: application/json' --data-binary "@$out/$network_name-create-request.json" &&
    [ "$http_status" = 201 ] || fail "Create failed for $network_name."
  network_id=$(jq -er '.Id | strings | select(test("^[a-f0-9]{64}$"))' "$out/$network_name-create.json") ||
    fail "Create did not return an exact network ID for $network_name."
  printf '%s %s\n' "$network_id" "$network_name" >> "$out/owned.ids"
  : > "$out/pending-create"

  request GET "/v$api/networks/$network_id" "$network_name-inspect" && [ "$http_status" = 200 ] &&
    owned "$network_id" "$network_name" "$out/$network_name-inspect.json" ||
    fail "Inspect did not confirm $network_name."
  jq -e --argjson internal "$internal" --arg subnet "$subnet" --arg gateway "$gateway" \
    --arg ip "$ipv4" --arg cidr "$cidr" '
    .Scope == "local" and .Driver == "bridge" and .Internal == $internal and
    .EnableIPv4 == true and .EnableIPv6 == false and .IPAM.Driver == "default" and
    (.IPAM.Config | length == 1) and (.IPAM.Config[0] |
      if $internal then .Subnet == $subnet and .Gateway == $gateway
      else (.Subnet | test($cidr)) and (.Gateway | test($ip)) and .Subnet != $subnet end)
  ' "$out/$network_name-inspect.json" >/dev/null || fail "Unexpected network data for $network_name."
}

trap 'finish $?' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

request GET /version version && [ "$http_status" = 200 ] || fail 'Could not read Docker API version.'
api=$(jq -er '.ApiVersion | strings | select(test("^1\\.[0-9]+$"))' "$out/version.json") ||
  fail 'The listener did not report a Docker API version.'
request GET "/v$api/networks" before && [ "$http_status" = 200 ] || fail 'Could not read baseline inventory.'
inventory "$out/before.json" > "$out/baseline.json"
jq -e --arg label "$label" --arg project "$project" \
  'all(.[]; .Labels[$label] != $project)' "$out/baseline.json" >/dev/null ||
  fail 'The disposable project label already exists in the baseline inventory.'

create_network "$project-ordinary" false
create_network "$project-internal" true
request GET "/v$api/networks" listed && [ "$http_status" = 200 ] || fail 'Could not list created networks.'
cut -d ' ' -f 1 "$out/owned.ids" | LC_ALL=C sort > "$out/expected.ids"
jq -er --arg label "$label" --arg project "$project" \
  'sort_by(.Id)[] | select(.Labels[$label] == $project) | .Id' "$out/listed.json" > "$out/listed.ids" &&
  cmp -s "$out/expected.ids" "$out/listed.ids" || fail 'List did not return both exact network IDs.'
