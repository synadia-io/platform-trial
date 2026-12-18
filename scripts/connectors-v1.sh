#!/usr/bin/env bash
#
# The connectors API of Control Plane V1 for test-connectors.sh. The script
# sources this file.

declare -r API_URL='localhost:8080/api'

ADMIN_TOKEN=$(grep ADMIN_TOKEN .env | cut -d= -f2 | tr -d '"')
# shellcheck disable=SC2034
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

team_id=$(api GET /core/beta/teams/ | jq --raw-output '.items[0].id')
system_id=$(api GET "/core/beta/teams/${team_id}/systems" | jq --raw-output '.items[] | select(.name == "trial") | .id')
ACCOUNT_ID=$(api GET "/core/beta/systems/${system_id}/accounts" | jq --raw-output '.items[] | select(.name == "trial") | .id')
if [ -z "$ACCOUNT_ID" ]; then
  red 'Could not find the trial account. Run ./scripts/start.sh --v1 --nex first.' >&2
  exit 1
fi
# shellcheck disable=SC2034
CONNECTOR_PAGE_PATH="/accounts/${ACCOUNT_ID}/connectors"

# Send the connector and workload logs of the trial account to a stream.
#   $1 = stream name
connectors_capture_logs() {
  local name="$1" streams
  streams=$(api GET "/core/beta/accounts/${ACCOUNT_ID}/jetstream/streams")
  if ! echo "$streams" | jq --exit-status --arg name "$name" '.items[] | select(.config.name == $name)' >/dev/null; then
    api POST "/core/beta/accounts/${ACCOUNT_ID}/jetstream/streams" --data "$(jq --null-input --compact-output \
      --arg name "$name" \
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
    --arg stream "${ACCOUNT_ID}.${name}" \
    '{connectors: true, workloads: true, connectors_log_stream: $stream, workloads_log_stream: $stream}')" >/dev/null
}

connectors_components() {
  api GET "/connectors/alpha/${ACCOUNT_ID}/components"
}

# Create a connector and print its ID.
#   $1 = connector name, $2 = component ref, $3 = connector config as a JSON object
connectors_create() {
  local name="$1" ref="$2" config="$3" collection component component_version schema template run_request body
  IFS=/ read -r collection component component_version <<< "$ref"
  schema=$(api GET "/connectors/alpha/${ACCOUNT_ID}/components/${ref}" | jq '.start_request_schema')
  template=$(echo "$schema" | jq '.template')
  run_request=$(echo "$schema" | jq --compact-output --argjson given "$config" '
    .inputs.properties
    | map_values([.properties // {} | to_entries[] | select(.value | has("default")) | {key, value: .value.default}] | from_entries)
    | . * $given')
  body=$(jq --null-input --compact-output \
    --arg name "$name" \
    --arg run_request "$run_request" \
    --argjson template "$template" \
    --arg collection "$collection" \
    --arg component "$component" \
    --arg version "$component_version" \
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
  api POST "/connectors/alpha/${ACCOUNT_ID}/" --data "$body" | jq --raw-output .id
}

connectors_get() {
  api GET "/connectors/alpha/${ACCOUNT_ID}/$1"
}

connectors_state() {
  connectors_get "$1" | jq --raw-output '.workload_state // empty'
}

connectors_remove() {
  api POST "/workloads/alpha/${ACCOUNT_ID}/$1/stop" >/dev/null
  api DELETE "/workloads/alpha/${ACCOUNT_ID}/$1" >/dev/null
}
