#!/usr/bin/env bash
#
# This script runs the Synadia Platform trial on your system by cloning the git
# repository, running Docker containers, and bootstrapping the system.

set -euo pipefail

# === Usage ===
declare debug=
declare interactive=
declare password_stdin=
declare branch=main
declare engine='docker'
# Flags forwarded as-is to start.sh
declare -a start_args=()

usage(){
>&2 cat <<EOF
Usage: $0 [<flags>]

Bootstrap the Synadia Platform trial

  -b, --branch <branch>
    Git branch to checkout (default: main)

  --debug
    Output all commands

  -h, --help
    Print this usage message

  -i, --interactive
    Prompt for Synadia container registry credentials interactively

  -m, --managed
    Run Control Plane V2 in managed mode (forwarded to start.sh)

  -n, --nex
    Start the Nex node (forwarded to start.sh)

  -p, --password-stdin
    Read the Synadia container registry password from stdin

  -P, --podman
    Run the whole stack with podman instead of docker (forwarded to start.sh)

  --v1
    Run Control Plane V1 instead of V2 (forwarded to start.sh)
EOF
exit 1
}

# Transform long flags to short flags without use of `eval`
args=( )
for arg; do
  case "$arg" in
    --branch)          args+=( -b );;
    --debug)           args+=( -e );;
    --help)            args+=( -h );;
    --interactive)     args+=( -i );;
    --managed)         args+=( -m );;
    --nex)             args+=( -n );;
    --password-stdin)  args+=( -p );;
    --podman)          args+=( -P );;
    --v1)              args+=( -1 );;
    *)                 args+=( "$arg" );;
  esac
done

# handle empty array
set -- "${args[@]+"${args[@]}"}"

# Handle args
while getopts '1b:ehimnpP' opt; do
  case $opt in
    1) start_args+=( --v1 ) ;;
    b) branch="$OPTARG" ;;
    e) debug=1 ;;
    h) usage ;;
    i) interactive=1 ;;
    m) start_args+=( --managed ) ;;
    n) start_args+=( --nex ) ;;
    p) password_stdin=1 ;;
    P) engine='podman'; start_args+=( --podman ) ;;
    *)
      >&2 echo "Unsupported option: $1"
      usage ;;
  esac
done

if [ -n "$debug" ]; then
  set -x
  pwd
fi

git clone https://github.com/synadia-io/platform-trial.git
cd ./platform-trial || (echo './platform-trial does not exist' || exit 1)
git checkout "$branch"

# shellcheck source=./common.sh
. ./scripts/common.sh

export SYNADIA_CR_SERVER="${SYNADIA_CR_SERVER:-registry.synadia.io}"
declare SYNADIA_CR_USERNAME="${SYNADIA_CR_USERNAME-}"
declare SYNADIA_CR_PASSWORD="${SYNADIA_CR_PASSWORD-}"
export SYNADIA_CR_USERNAME SYNADIA_CR_PASSWORD

if [ -n "$password_stdin" ]; then
  IFS= read -r SYNADIA_CR_PASSWORD </dev/stdin
fi

if [ -n "$interactive" ]; then
  read -rp "$SYNADIA_CR_SERVER username: " SYNADIA_CR_USERNAME < /dev/tty
fi

if [ -n "$interactive" ]; then
  read -srp "$SYNADIA_CR_SERVER password: " SYNADIA_CR_PASSWORD < /dev/tty
  echo # add newline after reading silent input
fi

if [ -z "$SYNADIA_CR_USERNAME" ] && [ -z "$SYNADIA_CR_PASSWORD" ]; then
  red "\nFailed to find Synadia container registry credentials\n\nSet $(bold SYNADIA_CR_USERNAME) and $(bold SYNADIA_CR_PASSWORD) environment variables or enable interactive mode with $(bold '--interactive')"
  exit 1
elif [ -z "$SYNADIA_CR_USERNAME" ]; then
  red "\nFailed to find Synadia container registry username\n\nSet $(bold SYNADIA_CR_USERNAME) environment variable or enable interactive mode with $(bold '--interactive')"
  exit 1
elif [ -z "$SYNADIA_CR_PASSWORD" ]; then
  red "\nFailed to find Synadia container registry password\n\nSet $(bold SYNADIA_CR_PASSWORD) environment variable, pipe from stdin with $(bold '--password-stdin'), or enable interactive mode with $(bold '--interactive')"
  exit 1
fi

echo "$SYNADIA_CR_PASSWORD" | "$engine" login --username "${SYNADIA_CR_USERNAME}" --password-stdin "$SYNADIA_CR_SERVER"

cd ./scripts
chmod u+x ./start.sh
./start.sh "${start_args[@]+"${start_args[@]}"}"
