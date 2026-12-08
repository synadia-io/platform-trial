#!/usr/bin/env bash
#
# This script checks that the S3 and MongoDB connectors run end to end. It
# starts MongoDB and SeaweedFS (an S3-compatible store) in containers, creates
# connectors with the connectors API, and checks that data moves through them.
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

connectors_api() {
  local op="$1" body="${2-}" reply
  reply=$(nats req --raw --timeout 60s "\$CONNECTORS.v1.${op}" "$body" 2>/dev/null) || {
    red "${op} failed: no reply" >&2
    return 1
  }
  if echo "$reply" | jq --exit-status 'type == "object" and has("error")' >/dev/null 2>&1; then
    red "${op} failed: ${reply}" >&2
    return 1
  fi
  echo "$reply"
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

connectors=()

print_connector_logs() {
  local id
  for id in "${connectors[@]+"${connectors[@]}"}"; do
    echo "Connector ${id}:" >&2
    connectors_api get "{\"id\":\"${id}\"}" >&2 || true
    echo >&2
  done
  bold '\nConnector containers:' >&2
  local container
  podman ps --all --format '{{.ID}} {{.Image}}' | grep ' registry.synadia.io/connector' \
    | while read -r container _; do
        echo "Container ${container}:" >&2
        podman logs --tail 200 "$container" 2>&1 | uniq | tail -n 20 >&2
      done
}

cleanup() {
  local rv=$? id
  set +e
  if [ "$rv" -ne 0 ]; then
    print_connector_logs
  fi
  for id in "${connectors[@]+"${connectors[@]}"}"; do
    connectors_api stop "{\"id\":\"${id}\"}" >/dev/null
    connectors_api delete "{\"id\":\"${id}\"}" >/dev/null
  done
  nats stream rm --force S3_OUT >/dev/null 2>&1
  nats stream rm --force S3_IN >/dev/null 2>&1
  nats stream rm --force MONGO >/dev/null 2>&1
  nats kv del --force s3-inlet-checkpoints >/dev/null 2>&1
  nats kv del --force mongo-checkpoints >/dev/null 2>&1
  compose rm --stop --force --volumes mongo seaweedfs >/dev/null 2>&1
  exit "$rv"
}
trap cleanup EXIT

# === Start the test services ===
compose up --detach --wait mongo seaweedfs
compose exec -T seaweedfs sh -c "echo 's3.bucket.create -name ${S3_BUCKET}' | weed shell -master=127.0.0.1:9333" >/dev/null

# === Find the connector components ===
components=$(connectors_api components.list)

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

# Create a connector and print its ID.
#   $1 = connector name, $2 = component ref, $3 = connector config as a JSON object
create_connector() {
  local name="$1" ref="$2" config="$3" collection component version body
  IFS=/ read -r collection component version <<< "$ref"
  body=$(jq --null-input --compact-output \
    --arg name "$name" \
    --arg collection "$collection" \
    --arg component "$component" \
    --arg version "$version" \
    --argjson config "$config" \
    '{
      name: $name,
      description: "Created by scripts/test-connectors.sh",
      collection: $collection,
      component: $component,
      version: $version,
      config: $config
    }')
  connectors_api create "$body" | jq --raw-output .id
}

wait_for_running() {
  local id="$1" state='' waited
  for (( waited = 0; waited < 120; waited += 3 )); do
    state=$(connectors_api get "{\"id\":\"${id}\"}" | jq --raw-output '.state // empty') || true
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
