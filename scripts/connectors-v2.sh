#!/usr/bin/env bash
#
# The connectors API of Control Plane V2 for test-connectors.sh. The script
# sources this file. Nex serves the API as the $CONNECTORS.v1 NATS service, and
# the requests go through nats-box with the trial creds.

ACCOUNT_ID=$(grep '^ACCOUNT_ID=' .env | cut -d= -f2 || true)
# shellcheck disable=SC2034
ADMIN_PASSWORD=$(grep '^ADMIN_PASSWORD=' .env | cut -d= -f2 || true)
# shellcheck disable=SC2034
CONNECTOR_PAGE_PATH="/accounts/${ACCOUNT_ID}/platform/connectors/connectors"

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

connectors_components() {
  connectors_api components.list
}

# Create a connector and print its ID.
#   $1 = connector name, $2 = component ref, $3 = connector config as a JSON object
connectors_create() {
  local name="$1" ref="$2" config="$3" collection component component_version body
  IFS=/ read -r collection component component_version <<< "$ref"
  body=$(jq --null-input --compact-output \
    --arg name "$name" \
    --arg collection "$collection" \
    --arg component "$component" \
    --arg version "$component_version" \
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

connectors_get() {
  connectors_api get "{\"id\":\"$1\"}"
}

connectors_state() {
  connectors_get "$1" | jq --raw-output '.state // empty'
}

connectors_remove() {
  connectors_api stop "{\"id\":\"$1\"}" >/dev/null
  connectors_api delete "{\"id\":\"$1\"}" >/dev/null
}
