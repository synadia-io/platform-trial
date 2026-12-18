#!/usr/bin/env bash
#
# Control Plane V2 steps for start.sh. start.sh sources this file after
# Control Plane is ready.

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

# Print the pairing code that a compose service logs while it waits for approval.
#   $1 = compose service, $2 = nkey of the component
pairing_code() {
  local service="$1" nkey="$2" code waited
  for (( waited = 0; waited < 60; waited += 3 )); do
    code=$($COMPOSE_CMD logs "$service" 2>/dev/null | grep -F "$nkey" \
      | grep -oE 'pairing_code[=":]+ *"?[0-9A-Z]{4}-[0-9A-Z]{4}' | tail -n1 | grep -oE '[0-9A-Z]{4}-[0-9A-Z]{4}$' || true)
    if [ -n "$code" ]; then
      echo "$code"
      return 0
    fi
    sleep 3
  done
  red "The ${service} service did not log its pairing code." >&2
  return 1
}

#   $1 = system ID, $2 = nkey, $3 = config as a JSON object, $4 = compose service
approve_platform_request() {
  local code
  code=$(pairing_code "$4" "$2")
  request POST "/systems/$1/platform-components/requests/$2/approve" \
    --data "$(jq --compact-output --null-input --argjson config "$3" --arg code "$code" '{config: $config, pairing_code: $code}')" >/dev/null
}

# === Start a Control Plane session ===
# shellcheck disable=SC2034
COOKIE_JAR=$(mktemp)
if [ "$CONTROL_PLANE_MODE" = managed ]; then
  declare -r ADMIN_USERNAME=admin
  # shellcheck disable=SC2155
  declare -r ADMIN_PASSWORD="$(generate_nuid)"
  echo "ADMIN_USERNAME=$ADMIN_USERNAME" >> .env
  echo "ADMIN_PASSWORD=$ADMIN_PASSWORD" >> .env
  bold '\nSaved ADMIN_USERNAME and ADMIN_PASSWORD to .env\n'

  request POST /auth/setup \
    --data "$(jq --compact-output --null-input --arg username "$ADMIN_USERNAME" --arg password "$ADMIN_PASSWORD" \
      '{username: $username, password: $password, name: "Admin"}')" >/dev/null
else
  request GET /auth/session >/dev/null
fi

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
echo "ACCOUNT_ID=$ACCOUNT_ID" >> .env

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
  export HTTP_GATEWAY_IMAGE="${SYNADIA_CR_SERVER}/http-gateway:2.0.0"
  $CONTAINER_ENGINE pull "$HTTP_GATEWAY_IMAGE"
fi
$COMPOSE_CMD up --detach --wait http-gateway

HTTP_GATEWAY_NKEY=$(wait_for_platform_request "$SYSTEM_ID" http_gateway http-gateway)
approve_platform_request "$SYSTEM_ID" "$HTTP_GATEWAY_NKEY" '{}' http-gateway
bold '\nApproved the HTTP Gateway platform component\n'

create_http_gateway_token() {
  local ui_token
  ui_token=$(request POST "/systems/$SYSTEM_ID/platform-ui-tokens" --data '{"type":"http_gateway"}' \
    | jq --raw-output .token)

  jq --compact-output --null-input --arg creds "$TRIAL_CREDS" \
    '{description: "trial", kind: "creds", creds: $creds}' \
    | curl --silent --show-error --fail \
      -H 'Content-Type: application/json' \
      -H "Pc-Token: $ui_token" \
      --data @- \
      "localhost:8080/api/v2/platform/systems/$SYSTEM_ID/http_gateway/api/tokens" \
    | jq --raw-output .secret
}
HTTP_GATEWAY_TOKEN=$(retry_with_backoff create_http_gateway_token) \
  || (rt=$?; red 'Failed to create an HTTP Gateway token' >&2; exit $rt)
echo "HTTP_GATEWAY_TOKEN=\"${HTTP_GATEWAY_TOKEN}\"" >> .env
bold '\nSaved HTTP_GATEWAY_TOKEN to .env\n'

# === Setup Schema Registry ===
if [ -z "${SCHEMA_REGISTRY_IMAGE-}" ]; then
  export SCHEMA_REGISTRY_IMAGE="${SYNADIA_CR_SERVER}/schema-registry:2.0.0"
  $CONTAINER_ENGINE pull "$SCHEMA_REGISTRY_IMAGE"
fi
$COMPOSE_CMD up --detach --wait schema-registry

SCHEMA_REGISTRY_NKEY=$(wait_for_platform_request "$SYSTEM_ID" schema_registry schema-registry)
approve_platform_request "$SYSTEM_ID" "$SCHEMA_REGISTRY_NKEY" '{}' schema-registry
bold '\nApproved the Schema Registry platform component\n'

enableSchemaRegistry() {
  request PUT "/accounts/${ACCOUNT_ID}/platform-components/schema_registry" --data '{}' >/dev/null
}
retry_with_backoff enableSchemaRegistry 20 \
  || (rt=$?; red 'Failed to enable Schema Registry on the trial account' >&2; exit $rt)
bold '\nEnabled Schema Registry on the trial account\n'

# Nex pulls connector images through the podman socket, which does not use the
# engine's login, so give Nex the registry credentials in an auth file.
write_registry_auth() {
  local auth='' file xtrace=''
  [[ $- == *x* ]] && xtrace=1
  set +x
  if [ -n "${SYNADIA_CR_USERNAME-}" ] && [ -n "${SYNADIA_CR_PASSWORD-}" ]; then
    auth=$(printf '%s:%s' "$SYNADIA_CR_USERNAME" "$SYNADIA_CR_PASSWORD" | base64 | tr -d '\n')
  else
    for file in "${REGISTRY_AUTH_FILE-}" "${XDG_RUNTIME_DIR-}/containers/auth.json" \
      "${HOME}/.config/containers/auth.json" "${HOME}/.docker/config.json"; do
      [ -f "$file" ] || continue
      auth=$(jq --raw-output --arg registry "$SYNADIA_CR_SERVER" '.auths[$registry].auth // empty' "$file" 2>/dev/null) || auth=''
      [ -n "$auth" ] && break
    done
  fi
  if [ -n "$auth" ] && [ "${GITHUB_ACTIONS-}" = true ]; then
    echo "::add-mask::${auth}"
  fi
  (
    umask 077
    jq --null-input --arg registry "$SYNADIA_CR_SERVER" --arg auth "$auth" \
      'if $auth == "" then {auths: {}} else {auths: {($registry): {auth: $auth}}} end' > registry-auth.json
  )
  if [ -z "$auth" ]; then
    red "Found no ${SYNADIA_CR_SERVER} credentials for Nex; connectors with private images will not start." >&2
    red "Set $(bold SYNADIA_CR_USERNAME) and $(bold SYNADIA_CR_PASSWORD), then run this script again." >&2
  fi
  if [ -n "$xtrace" ]; then
    set -x
  fi
}

start_nex_node() {
  write_registry_auth
  # Render the real config from the template (jq overwrites the placeholders)
  jq --arg node_seed "$(nk -gen server)" '.node_seed = $node_seed' \
    nex-ce.v2.config.json.template > nex-ce.config.json
  bold '\nRendered nex-ce.config.json from nex-ce.v2.config.json.template\n'

  # See the http-gateway pre-pull note above: fetch the private image with the
  # authenticated engine CLI before compose brings the service up. Set NEX_IMAGE
  # to run a local Nex image instead; start.sh then does not pull it.
  if [ -z "${NEX_IMAGE-}" ]; then
    export NEX_IMAGE="${SYNADIA_CR_SERVER}/nexce:2.0.1-podman"
    $CONTAINER_ENGINE pull "$NEX_IMAGE"
  fi
  $COMPOSE_CMD up --detach --wait nex

  local nex_nkey nex_config
  nex_nkey=$(wait_for_platform_request "$SYSTEM_ID" connectors nex)
  nex_config=$(jq --compact-output --null-input --arg catalog_id "$(generate_nuid)" \
    '{nexus_name: "trial", catalog_id: $catalog_id}')
  approve_platform_request "$SYSTEM_ID" "$nex_nkey" "$nex_config" nex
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

print_done() {
  if [ "$CONTROL_PLANE_MODE" = managed ]; then
    cat <<EOF
Done bootstrapping Synadia Platform, open the UI at $(link 'http://localhost:8080') and log in with:

    username: $(bold "$ADMIN_USERNAME")
    password: $(bold "$ADMIN_PASSWORD")
EOF
    if [ -n "$copy_password" ]; then
      copy_to_clipboard "$ADMIN_PASSWORD"
      echo -e 'Copied admin password to the clipboard'
    fi
  else
    cat <<EOF
Done bootstrapping Synadia Platform, open the UI at $(link 'http://localhost:8080').
Control Plane runs in standalone mode, so it does not ask you to log in.
EOF
  fi

  cat <<EOF

Check out the HTTP Gateway API documentation at $(link 'http://localhost:8081/api/')
EOF
}
