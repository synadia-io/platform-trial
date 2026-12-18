#!/usr/bin/env bash

set -euo pipefail

# Print text in bold
bold() {
  echo -e "\033[1m$1\033[22m"
}

# Print text in red
red() {
  echo -e "\033[31m$1\033[0m"
}

# Print a clickable link with display text
link() {
  link="$1"
  text="${2-$link}"
  printf "\e]8;;%s\a%s\e]8;;\a" "$link" "$text"
}

# Print the Control Plane version that start.sh saved in .env, or v2
control_plane_version() {
  local version=
  if [ -f .env ]; then
    version=$(grep '^CONTROL_PLANE_VERSION=' .env | cut -d= -f2 || true)
  fi
  echo "${version:-v2}"
}

# Print the compose file flags for a Control Plane version
compose_files() {
  echo "-f docker-compose.yaml -f docker-compose.$1.yaml"
}
