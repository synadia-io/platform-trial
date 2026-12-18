#!/usr/bin/env bash
#
# This script checks that the Synadia Platform trial is running correctly.
#
# Usage: ./scripts/test.sh [-p|--podman]

set -euo pipefail

# shellcheck source=./common.sh
. ./scripts/common.sh

# Container engine; docker by default, podman with --podman/-p
engine='docker'
case "${1-}" in
  -p|--podman) engine='podman' ;;
esac

version=$(control_plane_version)

compose() {
  local files
  read -ra files <<< "$(compose_files "$version")"
  if "$engine" compose version >/dev/null 2>&1; then
    "$engine" compose "${files[@]}" "$@"
  else
    "${engine}-compose" "${files[@]}" "$@"
  fi
}

# Check can connect to HTTP Gateway
HTTP_GATEWAY_TOKEN=$(grep HTTP_GATEWAY_TOKEN .env | cut -d= -f2 | tr -d '"')
curl -fsSL -X GET "http://127.0.0.1:8081/v1/kvm/buckets" \
  -H 'accept: application/json' \
  -H "authorization: $HTTP_GATEWAY_TOKEN"

# Check the trial account can add, list and remove a schema in Schema Registry
if [ "$version" = v2 ]; then
  nats() {
    compose run --rm -T nats-box "$@"
  }
  schema='{"definition":"{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}}}","format":"jsonschema"}'
  nats req --raw --timeout 10s '$SR.v1.ADD.trial-check' "$schema" >/dev/null
  if ! nats req --raw --timeout 10s '$SR.v1.LIST' '{}' | jq --exit-status '.schemas[] | select(.name == "trial-check")' >/dev/null; then
    red 'Schema Registry did not list the added schema' >&2
    exit 1
  fi
  nats req --raw --timeout 10s '$SR.v1.REMOVE.jsonschema.*.*.trial-check' '{}' >/dev/null
  bold '\nSchema Registry works.\n'
fi

# Check the Nex node started successfully.
# start.sh renders nex-ce.config.json only when it starts Nex, so skip otherwise.
if [ -f nex-ce.config.json ]; then
  if [ -z "$(compose ps --quiet nex)" ]; then
    red 'Nex container is not running' >&2
    exit 1
  fi

  # The node logs "nex node ready" shortly after the container starts
  ready=
  for _ in $(seq 1 30); do
    if compose logs nex 2>&1 | grep 'nex node ready' >/dev/null; then
      ready=1
      break
    fi
    sleep 1
  done
  if [ -z "$ready" ]; then
    red 'Nex node did not become ready' >&2
    compose logs nex >&2
    exit 1
  fi

  # The node can log "ready" even when a nexlet fails, so errors and a node
  # without agents also count as failures.
  full_log=$(compose logs nex 2>&1)
  last_start=$(printf '%s' "$full_log" | awk '/nex node ready/ { out = "" } { out = out $0 ORS } END { printf "%s", out }')

  if printf '%s' "$last_start" | grep -E '\[ERROR\]|nex node started without any agents' >&2; then
    red 'Nex node logged errors or started without any agents' >&2
    exit 1
  fi

  if ! printf '%s' "$full_log" | grep 'agent registered' >/dev/null; then
    red 'Nex node started without any agents' >&2
    printf '%s\n' "$full_log" >&2
    exit 1
  fi

  bold '\nNex node started successfully.'
fi
