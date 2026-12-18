#!/bin/bash
#
# Save the state and logs of every Docker and Podman container to a directory.
#
# Usage: ./scripts/collect-logs.sh [<dir>]

set -uo pipefail

dir="${1:-logs}"
mkdir -p "$dir"

for engine in docker podman; do
  command -v "$engine" >/dev/null 2>&1 || continue
  "$engine" info >/dev/null 2>&1 || continue
  "$engine" ps --all >"${dir}/${engine}-ps.txt" 2>&1
  for name in $("$engine" ps --all --format '{{.Names}}'); do
    "$engine" logs --timestamps "$name" >"${dir}/${engine}-${name}.log" 2>&1
  done
done

for file in "$dir"/*; do
  [ -f "$file" ] || continue
  echo "::group::${file}"
  tail -n 100 "$file"
  echo "::endgroup::"
done
