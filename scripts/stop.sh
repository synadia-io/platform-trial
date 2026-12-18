#!/bin/bash
#
# Stop the Synadia Platform trial containers started by start.sh.

set -euo pipefail

cd "$(dirname "$0")/.."

# shellcheck source=./common.sh
. ./scripts/common.sh

# Container engine; docker by default, podman with --podman/-p
engine='docker'
case "${1-}" in
  -p|--podman) engine='podman' ;;
esac

files=$(compose_files "$(control_plane_version)")
if "$engine" compose version >/dev/null 2>&1; then
  # shellcheck disable=SC2086
  $engine compose $files --profile connectors-test down --volumes
else
  # shellcheck disable=SC2086
  "${engine}-compose" $files --profile connectors-test down --volumes
fi
