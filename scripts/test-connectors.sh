#!/usr/bin/env bash
#
# This script checks that every connector in the catalog runs end to end. It
# starts MongoDB, SeaweedFS (an S3-compatible store), an MQTT broker and an HTTP
# server in containers, creates connectors with the Control Plane API, and checks
# that data moves through them. Then it saves a screenshot of each connector page
# with its logs to ./screenshots.
#
# Run it after `./scripts/start.sh --nex`.
#
# Usage: ./scripts/test-connectors.sh [-p|--podman] [--no-screenshots] [<test>...]
#
# Tests: s3-outlet s3-inlet mongodb generate http-source http-sink mqtt-source
# mqtt-sink. With no test names, the script runs all the
# tests and fails if the catalog has a component that no test covers.

set -euo pipefail

cd "$(cd "$(dirname "$0")/.." && pwd -P)"

# shellcheck source=./common.sh
. ./scripts/common.sh

declare -r ALL_TESTS=(s3-outlet s3-inlet mongodb generate http-source http-sink mqtt-source mqtt-sink)

# Print the "<component name>/<component class>" that a test covers
test_component() {
  case "$1" in
    s3-outlet) echo s3-outlet/outlet ;;
    s3-inlet) echo s3-inlet/inlet ;;
    mongodb) echo mongodb-inlet/inlet ;;
    generate) echo generate/inlet ;;
    http-source) echo http/inlet ;;
    http-sink) echo http/outlet ;;
    mqtt-source) echo mqtt/inlet ;;
    mqtt-sink) echo mqtt/outlet ;;
    *) return 1 ;;
  esac
}

engine='docker'
screenshots=1
tests=()
for arg; do
  case "$arg" in
    -p|--podman) engine='podman' ;;
    --no-screenshots) screenshots= ;;
    *)
      if ! test_component "$arg" >/dev/null; then
        red "Unknown argument: ${arg}" >&2
        exit 1
      fi
      tests+=("$arg") ;;
  esac
done
all_tests=
if [ "${#tests[@]}" -eq 0 ]; then
  tests=("${ALL_TESTS[@]}")
  all_tests=1
fi

compose() {
  if "$engine" compose version >/dev/null 2>&1; then
    "$engine" compose --profile connectors-test "$@"
  else
    "${engine}-compose" --profile connectors-test "$@"
  fi
}

declare -r API_URL='localhost:8080/api'
declare -r S3_URL='http://localhost:8333'
declare -r S3_BUCKET='trial'
declare -r S3_ACCESS_KEY='trialaccesskey'
declare -r S3_SECRET_KEY='trialsecretkey'
declare -r S3_REGION='us-east-1'
# Nex runs connectors as podman containers outside the compose network, so
# connectors reach the test services through the ports published on the host.
declare -r HOST_S3_ENDPOINT='host.docker.internal:8333'
declare -r HOST_MONGO_URI='mongodb://host.docker.internal:27017/?replicaSet=rs0&directConnection=true'
declare -r HOST_MQTT_URL='tcp://host.docker.internal:1883'
declare -r HOST_HTTP_URL='http://host.docker.internal:18090'
declare -r HTTP_URL='http://localhost:18090'
declare -r MESSAGE_COUNT=5
declare -r LOG_STREAM='logs'
declare -r PLAYWRIGHT_VERSION='1.66.0'
declare -r SCREENSHOT_DIR='screenshots'

ADMIN_TOKEN=$(grep ADMIN_TOKEN .env | cut -d= -f2 | tr -d '"')
ADMIN_PASSWORD=$(grep ADMIN_PASSWORD .env | cut -d= -f2 | tr -d '"')

api() {
  local method="$1" path="$2" body code
  body=$(mktemp)
  code=$(curl \
    --silent \
    --show-error \
    --connect-timeout 30 \
    --output "$body" \
    --write-out '%{http_code}' \
    -H "Authorization: Bearer $ADMIN_TOKEN" \
    -H 'Accept: application/json' \
    -H 'Content-Type: application/json' \
    -X "$method" \
    "${@:3}" \
    "${API_URL}${path}") || code=000
  if [ "$code" -ge 400 ] || [ "$code" = 000 ]; then
    red "${method} ${path} failed: [${code}] $(cat "$body")" >&2
    rm -f "$body"
    return 1
  fi
  cat "$body"
  rm -f "$body"
}

#   $1 = method, $2 = bucket, $3 = path in the bucket
s3() {
  local method="$1" bucket="$2" path="$3"
  curl \
    --fail-with-body \
    --silent \
    --show-error \
    --aws-sigv4 "aws:amz:${S3_REGION}:s3" \
    --user "${S3_ACCESS_KEY}:${S3_SECRET_KEY}" \
    -X "$method" \
    "${@:4}" \
    "${S3_URL}/${bucket}${path}"
}

nats() {
  compose run --rm -T nats-box "$@"
}

mongosh() {
  compose exec -T mongo mongosh --quiet "$@"
}

# Run a command until it prints a value of at least $2, for up to $3 seconds
wait_for_count() {
  local description="$1" want="$2" timeout="$3" got=0 waited
  shift 3
  for (( waited = 0; waited < timeout; waited += 3 )); do
    got=$("$@" 2>/dev/null) || got=0
    if [ "${got:-0}" -ge "$want" ]; then
      bold "${description}: ${got}/${want}"
      return 0
    fi
    sleep 3
  done
  red "${description}: ${got:-0}/${want} after ${timeout}s" >&2
  return 1
}

stream_messages() {
  nats stream info "$1" --json | jq '.state.messages'
}

add_stream() {
  nats stream add "$1" --subjects "$2" --storage file --replicas 1 --defaults "${@:3}" >/dev/null
}

#   $1 = bucket, $2 = key prefix
s3_object_count() {
  s3 GET "$1" "?list-type=2&prefix=${2-}" | grep -o '<Key>' | wc -l | tr -d ' '
}

http_post_count() {
  curl --silent --fail "${HTTP_URL}/count"
}

file_lines() {
  wc -l < "$1" | tr -d ' '
}

# === Find the trial account ===
team_id=$(api GET /core/beta/teams/ | jq --raw-output '.items[0].id')
system_id=$(api GET "/core/beta/teams/${team_id}/systems" | jq --raw-output '.items[] | select(.name == "trial") | .id')
ACCOUNT_ID=$(api GET "/core/beta/systems/${system_id}/accounts" | jq --raw-output '.items[] | select(.name == "trial") | .id')
if [ -z "$ACCOUNT_ID" ]; then
  red 'Could not find the trial account. Run ./scripts/start.sh --nex first.' >&2
  exit 1
fi

# === Capture the connector and workload logs ===
streams=$(api GET "/core/beta/accounts/${ACCOUNT_ID}/jetstream/streams")
if ! echo "$streams" | jq --exit-status --arg name "$LOG_STREAM" '.items[] | select(.config.name == $name)' >/dev/null; then
  api POST "/core/beta/accounts/${ACCOUNT_ID}/jetstream/streams" --data "$(jq --null-input --compact-output \
    --arg name "$LOG_STREAM" \
    '{
      name: $name,
      subjects: [$name],
      retention: "limits",
      max_consumers: -1,
      max_msgs: -1,
      max_msgs_per_subject: -1,
      max_bytes: -1,
      max_age: 0,
      storage: "file",
      discard: "old",
      num_replicas: 1,
      sealed: false,
      deny_delete: false,
      deny_purge: false,
      allow_rollup_hdrs: false,
      allow_direct: true
    }')" >/dev/null
fi
api PATCH "/core/beta/accounts/${ACCOUNT_ID}/" --data "$(jq --null-input --compact-output \
  --arg stream "${ACCOUNT_ID}.${LOG_STREAM}" \
  '{connectors: true, workloads: true, connectors_log_stream: $stream, workloads_log_stream: $stream}')" >/dev/null
bold "Connector and workload logs go to the ${LOG_STREAM} stream"

# === Find the connector components ===
components=$(api GET "/connectors/alpha/${ACCOUNT_ID}/components")

if [ -n "$all_tests" ]; then
  tested=$(for name in "${ALL_TESTS[@]}"; do test_component "$name"; done | jq --raw-input . | jq --slurp --compact-output .)
  untested=$(echo "$components" | jq --raw-output --argjson tested "$tested" \
    '.items[] | "\(.name)/\(.class)" | select(. as $c | $tested | index($c) | not)')
  if [ -n "$untested" ]; then
    red "No test covers these catalog components:" >&2
    red "$untested" >&2
    exit 1
  fi
fi

# Print "<collection>/<component>/<version>" for the latest version of a component
component_ref() {
  local name="$1" class="$2" ref
  ref=$(echo "$components" | jq --raw-output --arg name "$name" --arg class "$class" '
    .items[] | select(.name == $name and .class == $class)
    | "\(.collection.id)/\(.id)/\(.versions | map(.version) | sort | last)"' | head -n1)
  if [ -z "$ref" ]; then
    red "The connector catalog has no ${name} ${class}." >&2
    return 1
  fi
  echo "$ref"
}

# The IDs of the connectors this run created, and their test names at the same index
connectors=()
connector_names=()

connector_name() {
  local i
  for i in "${!connectors[@]}"; do
    if [ "${connectors[$i]}" = "$1" ]; then
      echo "${connector_names[$i]}"
      return
    fi
  done
}

print_connector_logs() {
  local id
  for id in "${connectors[@]+"${connectors[@]}"}"; do
    echo "Connector $(connector_name "$id") (${id}):" >&2
    api GET "/connectors/alpha/${ACCOUNT_ID}/${id}" >&2 || true
    echo >&2
  done
  bold '\nConnector containers:' >&2
  local container
  podman ps --all --format '{{.ID}} {{.Image}}' | grep -E ' (registry.synadia.io/connector|ghcr.io/synadia-io/native-connectors)' \
    | while read -r container _; do
        echo "Container ${container}:" >&2
        podman logs --tail 200 "$container" 2>&1 | uniq | tail -n 20 >&2
      done
}

take_screenshots() {
  local dir=.playwright i args=()
  if ! command -v npm >/dev/null 2>&1; then
    red 'Skipping the screenshots: npm not found.' >&2
    return 1
  fi
  for i in "${!connectors[@]}"; do
    args+=("${connector_names[$i]}=${connectors[$i]}")
  done
  [ "${#args[@]}" -gt 0 ] || return 0

  bold '\nTaking screenshots of the connectors\n'
  mkdir -p "$dir"
  npm install --prefix "$dir" --no-audit --no-fund --silent "playwright@${PLAYWRIGHT_VERSION}"
  if [ "$(uname -s)" = Linux ]; then
    npx --prefix "$dir" playwright install --with-deps chromium
  else
    npx --prefix "$dir" playwright install chromium
  fi
  cp scripts/screenshot-connectors.mjs "$dir/"
  rm -rf "$SCREENSHOT_DIR"
  ADMIN_PASSWORD="$ADMIN_PASSWORD" node "$dir/screenshot-connectors.mjs" "$SCREENSHOT_DIR" "$ACCOUNT_ID" "${args[@]}"
}

declare -r TEST_STREAMS=(S3_OUT S3_IN MONGO GENERATE HTTP_IN HTTP_OUT MQTT_IN MQTT_OUT)

cleanup() {
  local rv=$? id stream
  set +e
  if [ "$rv" -ne 0 ]; then
    print_connector_logs
  fi
  if [ -n "$screenshots" ]; then
    take_screenshots || rv=1
  fi
  for id in "${connectors[@]+"${connectors[@]}"}"; do
    api POST "/workloads/alpha/${ACCOUNT_ID}/${id}/stop" >/dev/null
    api DELETE "/workloads/alpha/${ACCOUNT_ID}/${id}" >/dev/null
  done
  for stream in "${TEST_STREAMS[@]}"; do
    nats stream rm --force "$stream" >/dev/null 2>&1
  done
  nats kv del --force s3-inlet-checkpoints >/dev/null 2>&1
  nats kv del --force mongo-checkpoints >/dev/null 2>&1
  compose rm --stop --force --volumes mongo seaweedfs mqtt http-server >/dev/null 2>&1
  exit "$rv"
}
trap cleanup EXIT

# Create a connector, record it for the cleanup, and set $id to its ID.
#   $1 = connector name, $2 = test name, $3 = run request as a JSON object
new_connector() {
  local name="$1" test="$2" run_request="$3" covered ref collection component version schema template body
  covered=$(test_component "$test")
  ref=$(component_ref "${covered%/*}" "${covered#*/}")
  IFS=/ read -r collection component version <<< "$ref"
  schema=$(api GET "/connectors/alpha/${ACCOUNT_ID}/components/${ref}" | jq '.start_request_schema')
  template=$(echo "$schema" | jq '.template')
  run_request=$(echo "$schema" | jq --compact-output --argjson given "$run_request" '
    .inputs.properties
    | map_values([.properties // {} | to_entries[] | select(.value | has("default")) | {key, value: .value.default}] | from_entries)
    | . * $given')
  body=$(jq --null-input --compact-output \
    --arg name "$name" \
    --arg run_request "$run_request" \
    --argjson template "$template" \
    --arg collection "$collection" \
    --arg component "$component" \
    --arg version "$version" \
    '{
      name: $name,
      description: "Created by scripts/test-connectors.sh",
      run_request: $run_request,
      template: $template,
      workload_lifecycle: "service",
      workload_type: "connector",
      collection_id: $collection,
      component_id: $component,
      component_version: $version,
      auction: {agent_type: "connector", tags: {}}
    }')
  id=$(api POST "/connectors/alpha/${ACCOUNT_ID}/" --data "$body" | jq --raw-output .id)
  connectors+=("$id")
  connector_names+=("$test")
}

wait_for_running() {
  local id="$1" state='' waited
  for (( waited = 0; waited < 120; waited += 3 )); do
    state=$(api GET "/connectors/alpha/${ACCOUNT_ID}/${id}" | jq --raw-output '.workload_state // empty') || true
    case "$state" in
      running) bold "Connector $(connector_name "$id") is running"; return 0 ;;
      error|stopped) break ;;
    esac
    sleep 3
  done
  red "Connector $(connector_name "$id") is not running (state: ${state:-unknown})" >&2
  return 1
}

id=

# Wombat source that reads a JetStream stream
#   $1 = stream, $2 = subject
jetstream_source() {
  jq --null-input --compact-output --arg stream "$1" --arg subject "$2" \
    '{input_type: "nats_jetstream", nats_stream: $stream, nats_subject: $subject}'
}

# Wombat sink that publishes to a subject that a JetStream stream captures
jetstream_sink() {
  jq --null-input --compact-output --arg subject "$1" \
    '{output_type: "nats_jetstream", nats_subject: $subject}'
}

s3_inputs=$(jq --null-input --compact-output \
  --arg bucket "$S3_BUCKET" \
  --arg region "$S3_REGION" \
  --arg endpoint "$HOST_S3_ENDPOINT" \
  --arg access_key "$S3_ACCESS_KEY" \
  --arg secret_key "$S3_SECRET_KEY" \
  '{bucket: $bucket, region: $region, endpoint: $endpoint, use_ssl: false, access_key: $access_key, secret_key: $secret_key}')

# JetStream -> S3
test_s3_outlet() {
  bold '\nTesting the s3-outlet sink\n'
  add_stream S3_OUT 's3.out.>'
  new_connector s3-outlet-test s3-outlet "$(jq --null-input --compact-output --argjson s3 "$s3_inputs" '{
    source: {target: "jetstream", stream: "S3_OUT", subject: "s3.out.>", durable: "s3-outlet-test"},
    sink: ($s3 + {key_prefix: "out/"})
  }')"
  wait_for_running "$id"

  nats pub s3.out.test '{"n":{{Count}}}' --count "$MESSAGE_COUNT" >/dev/null 2>&1
  wait_for_count 'S3 objects written by the s3-outlet sink' "$MESSAGE_COUNT" 90 s3_object_count "$S3_BUCKET" out/
}

# S3 -> JetStream
test_s3_inlet() {
  bold '\nTesting the s3-inlet source\n'
  add_stream S3_IN 's3.in.>'
  s3 PUT "$S3_BUCKET" /in/hello.json --data '{"hello":"s3"}' >/dev/null
  new_connector s3-inlet-test s3-inlet "$(jq --null-input --compact-output --argjson s3 "$s3_inputs" '{
    source: ($s3 + {key_prefix: "in/"}),
    sink: {target: "jetstream", stream: "S3_IN", subject: "s3.in.objects", checkpoint_bucket: "s3-inlet-checkpoints"}
  }')"

  wait_for_count 'Messages published by the s3-inlet source' 1 90 stream_messages S3_IN
}

# MongoDB -> JetStream
test_mongodb() {
  bold '\nTesting the mongodb-inlet source\n'
  mongosh --eval "db.getSiblingDB('trial').orders.insertMany([...Array(${MESSAGE_COUNT}).keys()].map(n => ({n})))" >/dev/null

  new_connector mongodb-inlet-test mongodb "$(jq --null-input --compact-output \
    --arg uri "$HOST_MONGO_URI" \
    '{
      source: {mongo_uri: $uri, database: "trial", collections: ["orders"], backfill: true},
      sink: {js_stream: "MONGO", subject_prefix: "mongo", stream_mode: "single", checkpoint_bucket: "mongo-checkpoints"}
    }')"
  wait_for_running "$id"

  wait_for_count 'Documents copied by the MongoDB backfill' "$MESSAGE_COUNT" 90 stream_messages MONGO

  mongosh --eval "db.getSiblingDB('trial').orders.insertMany([...Array(${MESSAGE_COUNT}).keys()].map(n => ({n, live: true})))" >/dev/null
  wait_for_count 'Documents copied by the MongoDB change stream' $(( MESSAGE_COUNT * 2 )) 90 stream_messages MONGO
}

# Generated messages -> JetStream
test_generate() {
  bold '\nTesting the generate source\n'
  add_stream GENERATE 'generate.>'
  new_connector generate-test generate "$(jq --null-input --compact-output \
    --argjson sink "$(jetstream_sink generate.messages)" \
    '{source: {generate_mapping: "root = {\"n\": counter()}", generate_interval: "1s"}, sink: $sink}')"
  wait_for_running "$id"

  wait_for_count 'Messages published by the generate source' "$MESSAGE_COUNT" 90 stream_messages GENERATE
}

# HTTP GET -> JetStream
test_http_source() {
  bold '\nTesting the http source\n'
  add_stream HTTP_IN 'http.in.>' --max-msgs 1000
  new_connector http-source-test http-source "$(jq --null-input --compact-output \
    --argjson sink "$(jetstream_sink http.in.responses)" \
    --arg url "${HOST_HTTP_URL}/" \
    '{source: {http_client_url: $url, http_client_verb: "GET"}, sink: $sink}')"
  wait_for_running "$id"

  wait_for_count 'Messages published by the http source' "$MESSAGE_COUNT" 90 stream_messages HTTP_IN
}

# JetStream -> HTTP POST
test_http_sink() {
  bold '\nTesting the http sink\n'
  add_stream HTTP_OUT 'http.out.>'
  new_connector http-sink-test http-sink "$(jq --null-input --compact-output \
    --argjson source "$(jetstream_source HTTP_OUT 'http.out.>')" \
    --arg url "${HOST_HTTP_URL}/post" \
    '{source: $source, sink: {http_client_url: $url, http_client_verb: "POST"}}')"
  wait_for_running "$id"

  nats pub http.out.test '{"n":{{Count}}}' --count "$MESSAGE_COUNT" >/dev/null 2>&1
  wait_for_count 'Requests sent by the http sink' "$MESSAGE_COUNT" 90 http_post_count
}

# MQTT -> JetStream
test_mqtt_source() {
  local waited
  bold '\nTesting the mqtt source\n'
  add_stream MQTT_IN 'mqtt.in.>'
  new_connector mqtt-source-test mqtt-source "$(jq --null-input --compact-output \
    --argjson sink "$(jetstream_sink mqtt.in.messages)" \
    --arg url "$HOST_MQTT_URL" \
    '{source: {ww_mqtt_3_urls: [$url], ww_mqtt_3_filters: {"trial/in/#": 1}, ww_mqtt_3_client_id: "mqtt-source-test"}, sink: $sink}')"
  wait_for_running "$id"

  # The broker drops messages that arrive before the connector subscribes, so
  # publish until the stream has them all.
  for (( waited = 0; waited < 90; waited += 3 )); do
    compose exec -T mqtt sh -c "for n in \$(seq ${MESSAGE_COUNT}); do mosquitto_pub -q 1 -t trial/in/test -m \"{\\\"n\\\":\$n}\"; done"
    if [ "$(stream_messages MQTT_IN 2>/dev/null || echo 0)" -ge "$MESSAGE_COUNT" ]; then
      break
    fi
    sleep 3
  done
  wait_for_count 'Messages published by the mqtt source' "$MESSAGE_COUNT" 3 stream_messages MQTT_IN
}

# JetStream -> MQTT
test_mqtt_sink() {
  local received
  bold '\nTesting the mqtt sink\n'
  add_stream MQTT_OUT 'mqtt.out.>'
  received=$(mktemp)
  compose exec -T mqtt mosquitto_sub -t trial/out -C "$MESSAGE_COUNT" -W 150 > "$received" &
  new_connector mqtt-sink-test mqtt-sink "$(jq --null-input --compact-output \
    --argjson source "$(jetstream_source MQTT_OUT 'mqtt.out.>')" \
    --arg url "$HOST_MQTT_URL" \
    '{source: $source, sink: {ww_mqtt_3_urls: [$url], ww_mqtt_3_topic: "trial/out", ww_mqtt_3_qos: 1, ww_mqtt_3_client_id: "mqtt-sink-test"}}')"
  wait_for_running "$id"

  nats pub mqtt.out.test '{"n":{{Count}}}' --count "$MESSAGE_COUNT" >/dev/null 2>&1
  wait_for_count 'Messages sent by the mqtt sink' "$MESSAGE_COUNT" 90 file_lines "$received"
}

# === Start the test services ===
compose up --detach --wait mongo seaweedfs mqtt http-server
compose exec -T seaweedfs sh -c "echo 's3.bucket.create -name ${S3_BUCKET}' | weed shell -master=127.0.0.1:9333" >/dev/null

for name in "${tests[@]}"; do
  "test_${name//-/_}"
done

bold "\nConnector tests passed: ${tests[*]}"
