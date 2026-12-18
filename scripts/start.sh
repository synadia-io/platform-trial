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
declare copy_password=
declare CONTROL_PLANE_VERSION=v2
declare CONTROL_PLANE_MODE=standalone
# Container engine used for the whole stack; docker by default, podman with --podman
declare CONTAINER_ENGINE='docker'

usage(){
>&2 cat <<EOF
Usage: $0 [<flags>]

Start the Synadia Platform trial

  -h, --help
    Print this usage message

  -m, --managed
    Run Control Plane V2 in managed mode, which asks you to log in

  -c, --copy-password
    Copy the admin password to the clipboard (Control Plane V1, or V2 in
    managed mode)

  -d, --detach
    Don't stop the Docker containers on SIGINT

  -n, --nex
    Start the Nex node without prompting (skipped automatically if podman or nk
    are missing)

  -o, --open
    Open the Control Plane UI in the default web browser automatically

  -p, --podman
    Run the whole stack with podman instead of docker

  --v1
    Run Control Plane V1 instead of V2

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
    --managed)       args+=( -m );;
    --copy-password) args+=( -c );;
    --detach)        args+=( -d );;
    --debug)         args+=( -e );;
    --nex)           args+=( -n );;
    --open)          args+=( -o );;
    --podman)        args+=( -p );;
    --v1)            args+=( -1 );;
    *)               args+=( "$arg" );;
  esac
done

# handle empty array
set -- "${args[@]+"${args[@]}"}"

# Handle args
# shellcheck disable=SC2034
while getopts '1hcdemnop' opt; do
  case $opt in
    1) CONTROL_PLANE_VERSION=v1 ;;
    h) usage ;;
    m) CONTROL_PLANE_MODE=managed ;;
    c) copy_password=1 ;;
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

if [ "$CONTROL_PLANE_VERSION" = v1 ] && [ "$CONTROL_PLANE_MODE" = managed ]; then
  red '--managed needs Control Plane V2' >&2
  usage
fi

if [ "$CONTROL_PLANE_MODE" = managed ]; then
  export CONTROL_PLANE_CONFIG=./syn-cp.v2.managed.yaml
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

# Copy to the clipboard, depending on what CLI tools are available
copy_to_clipboard() {
  # macOS
  if check_command pbcopy; then
    printf "%s" "$1" | pbcopy
   # WSL
  elif check_command clip.exe; then
    printf "%s" "$1" | clip.exe
  # Linux
  elif check_command xsel; then
    printf "%s" "$1" | xsel --input --clipboard
  # Linux
  elif check_command xclip; then
    printf "%s" "$1" | xclip -selection clipboard
  fi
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


# Resolve the compose command for the selected engine, preferring the built-in
# `<engine> compose` subcommand and falling back to the standalone binary.
declare COMPOSE_CMD=
set_compose_cmd() {
  set +e
  if "$CONTAINER_ENGINE" compose version >/dev/null 2>&1; then
    COMPOSE_CMD="$CONTAINER_ENGINE compose $(compose_files "$CONTROL_PLANE_VERSION")"
  elif check_command "${CONTAINER_ENGINE}-compose"; then
    COMPOSE_CMD="${CONTAINER_ENGINE}-compose $(compose_files "$CONTROL_PLANE_VERSION")"
  fi
  set -e
}

# === Common vars ===
export DOCKER_CLI_HINTS=false

declare -r SYNADIA_CR_SERVER="${SYNADIA_CR_SERVER:-registry.synadia.io}"

case "$CONTROL_PLANE_VERSION" in
  v1)
    declare -r BASE_URL='localhost:8080/api/core/beta'
    declare -r DEFAULT_CONTROL_PLANE_IMAGE="${SYNADIA_CR_SERVER}/control-plane:1.15"
    ;;
  v2)
    declare -r BASE_URL='localhost:8080/api/v2'
    declare -r DEFAULT_CONTROL_PLANE_IMAGE="${SYNADIA_CR_SERVER}/control-plane:2.1.0"
    ;;
esac

# Control Plane V1 sets this after the admin login
declare ADMIN_TOKEN=''
# Control Plane V2 keeps its session cookie in this file
declare COOKIE_JAR=''

# Make an API request
request() {
  METHOD="$1"
  URL="$BASE_URL$2"
  echo "$METHOD $URL" 1>&2

  local auth=()
  if [ -n "$ADMIN_TOKEN" ]; then
    auth=(-H "Authorization: Bearer $ADMIN_TOKEN")
  elif [ -n "$COOKIE_JAR" ]; then
    auth=(--cookie "$COOKIE_JAR" --cookie-jar "$COOKIE_JAR")
  fi

  OUTPUT_FILE=$(mktemp)
  HTTP_CODE=$(curl \
    "${auth[@]+"${auth[@]}"}" \
    -H 'Accept: application/json' \
    -H 'Content-Type: application/json' \
    -X "$METHOD" \
    --silent \
    --output "$OUTPUT_FILE" \
    --connect-timeout 30 \
    --write-out "%{http_code}" \
    "${@:3}" \
    "$URL") || {
    red "$METHOD $URL failed: curl exited with code $?" >&2
    exit 1
  }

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
  export CONTROL_PLANE_IMAGE="$DEFAULT_CONTROL_PLANE_IMAGE"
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
  if [ -n "$COOKIE_JAR" ]; then
    rm -f "$COOKIE_JAR"
  fi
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
    if $COMPOSE_CMD logs control-plane 2>&1 | grep 'control plane started' >/dev/null &&
      curl --silent --output /dev/null --max-time 5 localhost:8080/; then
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
printf 'CONTROL_PLANE_VERSION=%s\n' "$CONTROL_PLANE_VERSION" > .env
if [ -n "${CONTROL_PLANE_CONFIG-}" ]; then
  printf 'CONTROL_PLANE_CONFIG=%s\n' "$CONTROL_PLANE_CONFIG" >> .env
fi

# shellcheck source=/dev/null
. "./scripts/start-${CONTROL_PLANE_VERSION}.sh"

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

  start_nex_node
}

print_done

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
