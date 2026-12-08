#!/usr/bin/env bash
#
# This script checks that the S3 and MongoDB connectors run end to end. It
# starts MongoDB and SeaweedFS (an S3-compatible store) in containers, creates
# connectors with the connectors API, and checks that data moves through them.
#
# Run it after `./scripts/start.sh --nex`.
#
# Usage: ./scripts/test-connectors.sh [-p|--podman] [s3-outlet] [s3-inlet] [mongodb]
#
# With no test names, the script runs all the tests.

set -euo pipefail

cd "$(cd "$(dirname "$0")/.." && pwd -P)"

# shellcheck source=./common.sh
. ./scripts/common.sh

engine='docker'
tests=()
for arg; do
  case "$arg" in
    -p|--podman) engine='podman' ;;
    s3-outlet|s3-inlet|mongodb) tests+=("$arg") ;;
    *) red "Unknown argument: ${arg}" >&2; exit 1 ;;
  esac
done
if [ "${#tests[@]}" -eq 0 ]; then
  tests=(s3-outlet s3-inlet mongodb)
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
declare -r MESSAGE_COUNT=5

s3() {
  local method="$1" path="$2"
  curl \
    --fail-with-body \
    --silent \
    --show-error \
    --aws-sigv4 "aws:amz:${S3_REGION}:s3" \
    --user "${S3_ACCESS_KEY}:${S3_SECRET_KEY}" \
    -X "$method" \
    "${@:3}" \
    "${S3_URL}/${S3_BUCKET}${path}"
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

s3_object_count() {
  s3 GET "?list-type=2&prefix=${1-}" | grep -o '<Key>' | wc -l | tr -d ' '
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

has_component() {
  echo "$components" | jq --exit-status --arg name "$1" --arg class "$2" \
    'any(.items[]; .name == $name and .class == $class)' >/dev/null
}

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
      running) bold "Connector ${id} is running"; return 0 ;;
      error|stopped) break ;;
    esac
    sleep 3
  done
  red "Connector ${id} is not running (state: ${state:-unknown})" >&2
  return 1
}

s3_inputs=$(jq --null-input --compact-output \
  --arg bucket "$S3_BUCKET" \
  --arg region "$S3_REGION" \
  --arg endpoint "$HOST_S3_ENDPOINT" \
  --arg access_key "$S3_ACCESS_KEY" \
  --arg secret_key "$S3_SECRET_KEY" \
  '{bucket: $bucket, region: $region, endpoint: $endpoint, use_ssl: false, access_key: $access_key, secret_key: $secret_key}')

s3_aws_inputs=$(jq --null-input --compact-output \
  --arg bucket "$S3_BUCKET" \
  --arg region "$S3_REGION" \
  --arg endpoint "http://${HOST_S3_ENDPOINT}" \
  --arg id "$S3_ACCESS_KEY" \
  --arg secret "$S3_SECRET_KEY" \
  '{
    aws_s3_bucket: $bucket,
    aws_s3_region: $region,
    aws_s3_endpoint: $endpoint,
    aws_s3_force_path_style_urls: true,
    aws_s3_credentials_id: $id,
    aws_s3_credentials_secret: $secret
  }')

# JetStream -> S3
test_s3_outlet() {
  local ref run_request prefix
  bold '\nTesting the S3 outlet\n'
  nats stream add S3_OUT --subjects 's3.out.>' --storage file --replicas 1 --defaults >/dev/null

  if has_component s3-outlet outlet; then
    ref=$(component_ref s3-outlet outlet)
    prefix='out/'
    run_request=$(jq --null-input --compact-output --argjson s3 "$s3_inputs" '{
      source: {target: "jetstream", stream: "S3_OUT", subject: "s3.out.>", durable: "s3-outlet-test"},
      sink: ($s3 + {key_prefix: "out/"})
    }')
  else
    ref=$(component_ref s3 outlet)
    prefix=''
    run_request=$(jq --null-input --compact-output --argjson s3 "$s3_aws_inputs" '{
      source: {input_type: "nats_jetstream", nats_stream: "S3_OUT", nats_subject: "s3.out.>"},
      sink: $s3
    }')
  fi

  id=$(create_connector s3-outlet-test "$ref" "$run_request")
  connectors+=("$id")
  wait_for_running "$id"

  nats pub s3.out.test '{"n":{{Count}}}' --count "$MESSAGE_COUNT" >/dev/null 2>&1
  wait_for_count 'S3 objects written by the outlet' "$MESSAGE_COUNT" 90 s3_object_count "$prefix"
}

# S3 -> JetStream
test_s3_inlet() {
  local ref run_request
  bold '\nTesting the S3 inlet\n'
  nats stream add S3_IN --subjects 's3.in.>' --storage file --replicas 1 --defaults >/dev/null
  s3 PUT /in/hello.json --data '{"hello":"s3"}' >/dev/null

  if has_component s3-inlet inlet; then
    ref=$(component_ref s3-inlet inlet)
    run_request=$(jq --null-input --compact-output --argjson s3 "$s3_inputs" '{
      source: ($s3 + {key_prefix: "in/"}),
      sink: {target: "jetstream", stream: "S3_IN", subject: "s3.in.objects", checkpoint_bucket: "s3-inlet-checkpoints"}
    }')
  else
    ref=$(component_ref s3 inlet)
    run_request=$(jq --null-input --compact-output --argjson s3 "$s3_aws_inputs" '{
      source: ($s3 + {aws_s3_prefix: "in/"}),
      sink: {output_type: "nats_jetstream", nats_subject: "s3.in.objects"}
    }')
  fi

  id=$(create_connector s3-inlet-test "$ref" "$run_request")
  connectors+=("$id")

  wait_for_count 'Messages published by the S3 inlet' 1 90 stream_messages S3_IN
}

# MongoDB -> JetStream
test_mongodb() {
  bold '\nTesting the MongoDB inlet\n'
  mongosh --eval "db.getSiblingDB('trial').orders.insertMany([...Array(${MESSAGE_COUNT}).keys()].map(n => ({n})))" >/dev/null

  id=$(create_connector mongodb-inlet-test "$(component_ref mongodb-inlet inlet)" "$(jq --null-input --compact-output \
    --arg uri "$HOST_MONGO_URI" \
    '{
      source: {mongo_uri: $uri, database: "trial", collections: ["orders"], backfill: true},
      sink: {js_stream: "MONGO", subject_prefix: "mongo", stream_mode: "single", checkpoint_bucket: "mongo-checkpoints"}
    }')")
  connectors+=("$id")
  wait_for_running "$id"

  wait_for_count 'Documents copied by the MongoDB backfill' "$MESSAGE_COUNT" 90 stream_messages MONGO

  mongosh --eval "db.getSiblingDB('trial').orders.insertMany([...Array(${MESSAGE_COUNT}).keys()].map(n => ({n, live: true})))" >/dev/null
  wait_for_count 'Documents copied by the MongoDB change stream' $(( MESSAGE_COUNT * 2 )) 90 stream_messages MONGO
}

for name in "${tests[@]}"; do
  "test_${name//-/_}"
done

bold "\nConnector tests passed: ${tests[*]}"
