#!/usr/bin/env bash
#
# This script runs the Synadia Platform trial on your system by running Docker
# containers and bootstrapping the system.

# shellcheck disable=SC2181

set -euo pipefail

# Use the physical path: compose builds bind-mount sources from the working
# directory, and a symlinked path such as macOS /tmp (-> /private/tmp) does not
# exist inside the podman machine VM, so podman mounts an empty directory.
cd "$(cd "$(dirname "$0")/.." && pwd -P)"

# shellcheck source=./common.sh
. ./scripts/common.sh

# === Usage ===
declare debug=
declare detach=
declare nex=
declare open=
# Container engine used for the whole stack; docker by default, podman with --podman
declare CONTAINER_ENGINE='docker'

usage(){
>&2 cat <<EOF
Usage: $0 [<flags>]

Start the Synadia Platform trial

  -h, --help
    Print this usage message

  -d, --detach
    Don't stop the Docker containers on SIGINT

  -n, --nex
    Start the Nex node without prompting (skipped automatically if podman or nk
    are missing)

  -o, --open
    Open the Control Plane UI in the default web browser automatically

  -p, --podman
    Run the whole stack with podman instead of docker

  --debug
    Output all commands
EOF
exit 1
}

# Transform long flags to short flags without use of `eval`
args=( )
for arg; do
  case "$arg" in
    --help)          args+=( -h );;
    --detach)        args+=( -d );;
    --debug)         args+=( -e );;
    --nex)           args+=( -n );;
    --open)          args+=( -o );;
    --podman)        args+=( -p );;
    *)               args+=( "$arg" );;
  esac
done

# handle empty array
set -- "${args[@]+"${args[@]}"}"

# Handle args
while getopts 'hdenop' opt; do
  case $opt in
    h) usage ;;
    d) detach=1 ;;
    e) debug=1 ;;
    n) nex=1 ;;
    o) open=1 ;;
    p) CONTAINER_ENGINE='podman' ;;
    *)
      >&2 echo "Unsupported option: $1"
      usage ;;
  esac
done

if [ -n "$debug" ]; then
  set -x
  pwd
fi

# === Common functions ===
# check if the command exists
check_command() {
  command -v "$1" >/dev/null 2>&1
}

# generate a NUID (https://github.com/nats-io/nuid): 22 base62 characters
generate_nuid() {
  LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 22 || true
}

# find control-plane container errors
find_errors() {
  $COMPOSE_CMD logs control-plane | grep -C1 '\[ERROR\]'
}

# Retry the command until it succeeds or the retry limit is reached
retry_with_backoff() {
  set +e
  CMD="$1"
  MAX_RETRY="${2-10}"
  RESULT="$($CMD)"
  rt="$?"
  local retries=1
  while [ "$rt" -ne 0 ]; do
    sleep 1
    echo "Retrying... ($retries/$MAX_RETRY)" >&2
    RESULT="$($CMD)"
    rt="$?"
    (( retries+=1 ))
    if [ $retries -gt "$MAX_RETRY" ]; then
      red "Max retries reached ($MAX_RETRY)" >&2
      exit "$rt"
    fi
  done
  printf '%s' "$RESULT"
  set -e
}

# Detect the host Podman socket path in an OS-agnostic way. On macOS the socket
# is exposed by `podman machine`; on Linux it is the native (rootless or
# rootful) service socket.
detect_podman_socket() {
  case "$(uname -s)" in
    Darwin)
      local state rootful uid
      state=$(podman machine inspect --format '{{.State}}' 2>/dev/null | head -n1)
      [ "$state" = 'running' ] || return 0

      rootful=$(podman machine inspect --format '{{.Rootful}}' 2>/dev/null | head -n1)
      if [ "$rootful" = 'true' ]; then
        echo '/run/podman/podman.sock'
      else
        # Rootless machines serve the socket under the VM user's runtime dir.
        uid=$(podman machine ssh id -u 2>/dev/null | tr -d '[:space:]')
        echo "/run/user/${uid:-1000}/podman/podman.sock"
      fi
      ;;
    *)
      podman info --format '{{.Host.RemoteSocket.Path}}' 2>/dev/null | head -n1
      ;;
  esac
}

wait_for_platform_request() {
  local system_id="$1" component_type="$2" name="$3" nkey waited
  for (( waited = 0; waited < 120; waited += 3 )); do
    nkey=$(request GET "/systems/${system_id}/platform-components/requests" 2>/dev/null \
      | jq --raw-output --arg type "$component_type" --arg name "$name" \
        '[.items[] | select(.type == $type and .name == $name and .status == "pending")] | first | .nkey // empty')
    if [ -n "$nkey" ]; then
      echo "$nkey"
      return 0
    fi
    sleep 3
  done
  red "The ${component_type} component ${name} did not ask Control Plane to join the system." >&2
  return 1
}

approve_platform_request() {
  request POST "/systems/$1/platform-components/requests/$2/approve" \
    --data "$(jq --compact-output --null-input --argjson config "$3" '{config: $config}')" >/dev/null
}

# Resolve the compose command for the selected engine, preferring the built-in
# `<engine> compose` subcommand and falling back to the standalone binary.
declare COMPOSE_CMD=
set_compose_cmd() {
  set +e
  if "$CONTAINER_ENGINE" compose version >/dev/null 2>&1; then
    COMPOSE_CMD="$CONTAINER_ENGINE compose"
  elif check_command "${CONTAINER_ENGINE}-compose"; then
    COMPOSE_CMD="${CONTAINER_ENGINE}-compose"
  fi
  set -e
}

# === Common vars ===
export DOCKER_CLI_HINTS=false

declare -r BASE_URL='localhost:8080/api/v2'

declare -r SYNADIA_CR_SERVER="${SYNADIA_CR_SERVER:-registry.synadia.io}"

# Make an API request
request() {
  METHOD="$1"
  URL="$BASE_URL$2"
  echo "$METHOD $URL" 1>&2

  OUTPUT_FILE=$(mktemp)
  HTTP_CODE=$(curl \
    -H 'Accept: application/json' \
    -H 'Content-Type: application/json' \
    -X "$METHOD" \
    --silent \
    --output "$OUTPUT_FILE" \
    --connect-timeout 30 \
    --write-out "%{http_code}" \
    "${@:3}" \
    "$URL")

  if [ "${HTTP_CODE}" -gt 399 ]; then
    red "$1 $URL failed with response: [$HTTP_CODE] $(cat "$OUTPUT_FILE")" >&2
    exit "${HTTP_CODE}"
  fi
  cat "$OUTPUT_FILE"
  rm "$OUTPUT_FILE"
}

# === Verify required commands ===
docker_error_msg=$(cat <<EOF

If you do not have Docker installed, refer to the $(link 'https://docs.docker.com/get-docker/' 'Get Docker') documentation for instructions on how to install Docker Desktop or $(link 'https://docs.docker.com/engine/install/' 'Docker Engine') on your plaform.

An alternate option is $(link 'https://podman.io/' 'Podman'), which is a daemonless container engine that can be used as a drop-in replacement for Docker.
If this is preferred, and $(bold 'podman compose') is configured properly, any reference to $(bold 'docker') in the commands below can be replaced with $(bold 'podman').
EOF
)

if ! check_command "$CONTAINER_ENGINE"; then
  echo -e "missing $(bold "$CONTAINER_ENGINE")$docker_error_msg"
  exit 1
fi

set_compose_cmd
if [ -z "$COMPOSE_CMD" ]; then
  echo -e "missing $(bold "$CONTAINER_ENGINE compose") (or $(bold "${CONTAINER_ENGINE}-compose"))$docker_error_msg 2>&1" >&2
  exit 1
fi

if ! check_command jq 2>&1; then
  echo -e "missing $(bold jq); install at $(link 'https://jqlang.github.io/jq/' 'https://jqlang.github.io/jq/')" >&2
  exit 1
fi

# === Prerequisites ===
# Make sure we have permission to pull from the container registry
if [ -z "${CONTROL_PLANE_IMAGE-}" ]; then
  export CONTROL_PLANE_IMAGE="${SYNADIA_CR_SERVER}/control-plane:2.1.0-rc.0"
  $CONTAINER_ENGINE pull "$CONTROL_PLANE_IMAGE" \
    || (echo -e "\nMake sure to run $(bold "$CONTAINER_ENGINE login ${SYNADIA_CR_SERVER}")\n\nIf you do not have credentials for the container registry, $(link 'https://synadia.com/platform/trial' 'sign up here')." && exit 1)
fi

# === Start Control Plane ===
docker_cleanup() {
  $COMPOSE_CMD down --volumes
  exit 0
}

print_control_plane_errors() {
  rv=$?
  if [ "$rv" -ne 0 ]; then
    $COMPOSE_CMD logs control-plane | grep '\[ERROR\]'
  fi
  exit "$rv"
}

CONTAINER_RUNNING_COUNT=$($COMPOSE_CMD ps --status running --format json)
if [ -n "$CONTAINER_RUNNING_COUNT" ]; then
  red 'platform-trial is already running, exiting.' >&2
  exit 1
fi

# Stop the compose stack on interrupt
if [ -z "$detach" ]; then
  trap docker_cleanup SIGINT
fi

# Print errors from control-plane container if non-zero exit
trap print_control_plane_errors EXIT

$COMPOSE_CMD up --detach control-plane
echo 'Waiting for control-plane to be ready...'

# Poll the logs rather than follow them: a followed log can block forever when
# the container exits before it logs the ready message.
wait_for_control_plane() {
  local waited
  for (( waited = 0; waited < 120; waited += 2 )); do
    if $COMPOSE_CMD logs control-plane 2>&1 | grep --quiet 'control plane started'; then
      return 0
    fi
    if [ -z "$($COMPOSE_CMD ps --quiet --status running control-plane)" ]; then
      red 'control-plane exited before it was ready:' >&2
      $COMPOSE_CMD logs control-plane >&2
      return 1
    fi
    sleep 2
  done

  red 'control-plane did not become ready within 120s:' >&2
  $COMPOSE_CMD logs control-plane >&2
  return 1
}

wait_for_control_plane
echo 'control-plane is ready.'

# Wait until control-plane succesfully starts before (over)writing .env file
printf '' > .env

# === Create the system ===
SYSTEM_ID=$(request POST /systems \
  --data "$(cat <<EOF | jq --compact-output
{
  "name": "trial",
  "url": "nats://host.docker.internal:4222",
  "override_urls": [
    "nats://host.docker.internal:4222",
    "nats://host.docker.internal:4223",
    "nats://host.docker.internal:4224"
  ],
  "jetstream_enabled": true
}
EOF
)" | jq --raw-output .id)

# === Configure NATS Settings ===
request GET "/systems/$SYSTEM_ID/config" | jq --raw-output . > shared.conf

# === Start the NATS cluster ===
$COMPOSE_CMD up --detach --wait nats1 nats2 nats3

# Wait until NATS system is connected to control plane
checkSystemConnection() {
  request POST "/systems/$SYSTEM_ID/test" >/dev/null
}
retry_with_backoff checkSystemConnection || (rt=$?; red 'System failed to connect to NATS server' >&2; exit $rt)

# === Create a user and account ===
ACCOUNT_ID=$(request POST "/systems/$SYSTEM_ID/accounts" \
  --data "$(cat <<EOF | jq --compact-output
{
  "name": "trial",
  "limits": {
    "subs": -1,
    "data": -1,
    "payload": -1,
    "imports": -1,
    "exports": -1,
    "wildcards": true,
    "conn": -1,
    "leaf": -1,
    "disk_storage": -1,
    "mem_storage": -1,
    "streams": -1,
    "consumer": -1
  }
}
EOF
)" | jq --raw-output .id)

SK_GROUP_ID=$(request GET "/accounts/${ACCOUNT_ID}" \
  | jq --raw-output '.signing_key_groups[] | select(.name == "Default") | .id')

NATS_USER_ID=$(request POST "/accounts/${ACCOUNT_ID}/nats-users" \
  --data "$(jq --compact-output --null-input --arg sk "$SK_GROUP_ID" '{name: "trial", sk_group_id: $sk}')" \
  | jq --raw-output .id)

TRIAL_CREDS=$(request POST "/nats-users/${NATS_USER_ID}/creds" | jq --raw-output .creds)
printf '%s\n' "$TRIAL_CREDS" > trial.creds

# === Setup HTTP Gateway ===
# Pre-pull with the engine CLI: `<engine> compose` may delegate to a provider
# (e.g. docker-compose) that does not share the engine's registry auth, so the
# authenticated `<engine> pull` must fetch this private image first.
if [ -z "${HTTP_GATEWAY_IMAGE-}" ]; then
  export HTTP_GATEWAY_IMAGE="${SYNADIA_CR_SERVER}/http-gateway:2.0.0-rc.0"
  $CONTAINER_ENGINE pull "$HTTP_GATEWAY_IMAGE"
fi
$COMPOSE_CMD up --detach --wait http-gateway

HTTP_GATEWAY_NKEY=$(wait_for_platform_request "$SYSTEM_ID" http_gateway http-gateway)
approve_platform_request "$SYSTEM_ID" "$HTTP_GATEWAY_NKEY" '{}'
bold '\nApproved the HTTP Gateway platform component\n'

create_http_gateway_token() {
  local cookies ui_token
  cookies=$(mktemp)
  curl --silent --show-error --fail --cookie-jar "$cookies" "$BASE_URL/auth/session" >/dev/null
  ui_token=$(curl --silent --show-error --fail --cookie "$cookies" \
    -H 'Content-Type: application/json' \
    --data '{"type":"http_gateway"}' \
    "$BASE_URL/systems/$SYSTEM_ID/platform-ui-tokens" | jq --raw-output .token)
  rm -f "$cookies"

  jq --compact-output --null-input --arg creds "$TRIAL_CREDS" \
    '{description: "trial", kind: "creds", creds: $creds}' \
    | curl --silent --show-error --fail \
      -H 'Content-Type: application/json' \
      -H "Pc-Token: $ui_token" \
      --data @- \
      "localhost:8080/api/v2/platform/systems/$SYSTEM_ID/http_gateway/api/tokens" \
    | jq --raw-output .secret
}
HTTP_GATEWAY_TOKEN=$(retry_with_backoff create_http_gateway_token 30) \
  || (rt=$?; red 'Failed to create an HTTP Gateway token' >&2; exit $rt)
echo "HTTP_GATEWAY_TOKEN=\"${HTTP_GATEWAY_TOKEN}\"" >> .env
bold '\nSaved HTTP_GATEWAY_TOKEN to .env\n'

# === Setup Schema Registry ===
if [ -z "${SCHEMA_REGISTRY_IMAGE-}" ]; then
  export SCHEMA_REGISTRY_IMAGE="${SYNADIA_CR_SERVER}/schema-registry:2.0.0-rc.0"
  $CONTAINER_ENGINE pull "$SCHEMA_REGISTRY_IMAGE"
fi
$COMPOSE_CMD up --detach --wait schema-registry

SCHEMA_REGISTRY_NKEY=$(wait_for_platform_request "$SYSTEM_ID" schema_registry schema-registry)
approve_platform_request "$SYSTEM_ID" "$SCHEMA_REGISTRY_NKEY" '{}'
bold '\nApproved the Schema Registry platform component\n'

enableSchemaRegistry() {
  request PUT "/accounts/${ACCOUNT_ID}/platform-components/schema_registry" --data '{}' >/dev/null
}
retry_with_backoff enableSchemaRegistry 20 \
  || (rt=$?; red 'Failed to enable Schema Registry on the trial account' >&2; exit $rt)
bold '\nEnabled Schema Registry on the trial account\n'

# === Setup Nex (optional) ===
# Nex is optional: it is skipped when its prerequisites (podman, nk) are missing,
# and otherwise the user is asked unless --nex was passed.
start_nex() {
  if [ -z "$nex" ]; then
    if [ -t 0 ]; then
      printf 'Do you want to start a Nex node? [y/N] '
      read -r reply
      case "$reply" in
        [Yy]*) ;;
        *) bold '\nSkipping Nex.\n'; return 0 ;;
      esac
    else
      bold '\nSkipping Nex (no interactive terminal; pass --nex to enable).\n'
      return 0
    fi
  fi

  # Prerequisites - skip with a note rather than failing the whole trial
  if ! check_command podman; then
    bold '\nSkipping Nex: podman not found (Nex needs it to run workloads).'
    bold "Install podman ($(link 'https://podman.io/docs/installation' 'https://podman.io/docs/installation')) and re-run with $(bold '--nex') to enable it.\n"
    return 0
  fi
  if ! check_command nk; then
    bold '\nSkipping Nex: nk not found (Nex needs it to generate a node seed).'
    bold "Install nk with $(bold 'go install github.com/nats-io/nkeys/nk@latest') and re-run with $(bold '--nex') to enable it.\n"
    return 0
  fi

  # Detect the host Podman socket so the Nex container can run workloads
  PODMAN_SOCK=$(detect_podman_socket)
  if [ -z "$PODMAN_SOCK" ]; then
    bold '\nSkipping Nex: could not detect a running Podman socket. Is Podman running? (macOS: `podman machine start`)\n'
    return 0
  fi
  export PODMAN_SOCK
  bold "\nUsing Podman socket: ${PODMAN_SOCK}\n"

  # Render the real config from the template (jq overwrites the placeholders)
  jq --arg node_seed "$(nk -gen server)" '.node_seed = $node_seed' \
    nex-ce.config.json.template > nex-ce.config.json
  bold '\nRendered nex-ce.config.json from nex-ce.config.json.template\n'

  # See the http-gateway pre-pull note above: fetch the private image with the
  # authenticated engine CLI before compose brings the service up. Set NEX_IMAGE
  # to run a local Nex image instead; start.sh then does not pull it.
  if [ -z "${NEX_IMAGE-}" ]; then
    export NEX_IMAGE="${SYNADIA_CR_SERVER}/nexce:2.0.0-rc.1-podman"
    $CONTAINER_ENGINE pull "$NEX_IMAGE"
  fi
  $COMPOSE_CMD up --detach --wait nex

  local nex_nkey nex_config
  nex_nkey=$(wait_for_platform_request "$SYSTEM_ID" connectors nex)
  nex_config=$(jq --compact-output --null-input --arg catalog_id "$(generate_nuid)" \
    '{nexus_name: "trial", catalog_id: $catalog_id}')
  approve_platform_request "$SYSTEM_ID" "$nex_nkey" "$nex_config"
  bold '\nApproved the Nex connectors platform component\n'

  count_connector_agents() {
    $COMPOSE_CMD logs nex 2>&1 | grep --count 'agent registered name=connectors-podman' || true
  }

  wait_for_nex_agents() {
    local restarts=3 waited seen

    for (( attempt = 0; attempt <= restarts; attempt++ )); do
      # Give the node up to 45s to register before deciding it is stuck.
      for (( waited = 0; waited < 45; waited += 5 )); do
        seen=$(count_connector_agents)
        if [ "$seen" -gt 0 ]; then
          bold '\nNex node started with the connectors agent registered.\n'
          return 0
        fi
        sleep 5
      done

      if [ "$attempt" -eq "$restarts" ]; then
        break
      fi

      bold "\nNex node has no connectors agent yet; restarting it ($(( attempt + 1 ))/${restarts})...\n"
      $COMPOSE_CMD restart nex >/dev/null
    done

    red 'Nex node started without the connectors agent.' >&2
    red 'Connectors will not run. Check the logs:' >&2
    red "  $COMPOSE_CMD logs nex" >&2
    return 1
  }

  wait_for_nex_agents

  enableConnectors() {
    request PUT "/accounts/${ACCOUNT_ID}/platform-components/connectors" --data '{}' >/dev/null
  }
  retry_with_backoff enableConnectors 20 \
    || (rt=$?; red 'Failed to enable connectors on the trial account' >&2; exit $rt)
  bold '\nEnabled connectors on the trial account\n'
}

cat <<EOF
Done bootstrapping Synadia Platform, open the UI at $(link 'http://localhost:8080').
Control Plane runs in standalone mode, so it does not ask you to log in.

Check out the HTTP Gateway API documentation at $(link 'http://localhost:8081/api/')
EOF

# Ask about / start Nex only after the Control Plane and HTTP Gateway are ready
start_nex

# if --open, open the browser to control plane
if [ -n "$open" ]; then
  case "$(uname -s)" in
    Linux)
      if check_command xdg-open; then
        xdg-open "http://localhost:8080"
      fi
      ;;
    Darwin)
      open "http://localhost:8080"
      ;;
  esac
fi
