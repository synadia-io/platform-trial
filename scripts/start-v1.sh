#!/usr/bin/env bash
#
# Control Plane V1 steps for start.sh. start.sh sources this file after
# Control Plane is ready.

# generate an alphanumeric password with openssl, falling back if openssl is not installed
generate_password() {
  if check_command openssl; then
    openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 16
  else
    printf 'admin'
  fi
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

# Enable a platform component on the system and return its `pcm_` token. The flow
# is: enable the component, re-read the system to find the component ID, then
# fetch the component token.
#   $1 = system ID, $2 = component type (e.g. "workloads", "catalog")
#   $3 = optional component config as a JSON object (e.g. {"catalog_id":"..."})
get_platform_component_token() {
  local system_id="$1"
  local component_type="$2"
  local config="${3-}"

  local body
  if [ -n "$config" ]; then
    body=$(jq --compact-output --null-input --arg type "$component_type" --argjson config "$config" \
      '{type: $type, enabled: true, config: $config}')
  else
    body=$(jq --compact-output --null-input --arg type "$component_type" '{type: $type, enabled: true}')
  fi

  request PATCH "/systems/${system_id}/platform-components/" --data "$body" >/dev/null

  local component_id
  component_id=$(request GET "/systems/${system_id}" \
    | jq --raw-output --arg type "$component_type" '.platform_components.components[] | select(.type == $type) | .id')

  if [ -z "$component_id" ] || [ "$component_id" = 'null' ]; then
    red "Failed to find ${component_type} platform component ID for system ${system_id}" >&2
    exit 1
  fi

  request GET "/systems/${system_id}/platform-components/${component_id}/tokens" | jq --raw-output .token
}

declare -r ADMIN_USERNAME=admin
# shellcheck disable=SC2155
declare -r ADMIN_PASSWORD="$(generate_password)"

echo "ADMIN_USERNAME=$ADMIN_USERNAME" >> .env
echo "ADMIN_PASSWORD=$ADMIN_PASSWORD" >> .env
bold '\nSaved ADMIN_USERNAME and ADMIN_PASSWORD to .env\n'

# === Login to Control Plane ===
ADMIN_TOKEN=$(request POST /admin/app-user/ \
  --data "$(cat <<EOF | jq --compact-output
{
  "username": "$ADMIN_USERNAME",
  "password": "$ADMIN_PASSWORD",
  "generate_token": true
}
EOF
)" | jq --raw-output .token)

echo "ADMIN_TOKEN=\"${ADMIN_TOKEN}\"" >> .env
bold '\nSaved ADMIN_TOKEN to .env\n'

TEAM_ID=$(request GET /teams/ | jq --raw-output '.items[0].id')

SYSTEM_RESPONSE=$(request POST "/teams/${TEAM_ID}/systems" \
  --data "$(cat <<EOF | jq --compact-output
{
  "name": "trial",
  "url": "nats://host.docker.internal:4222,nats://host.docker.internal:4223,nats://host.docker.internal:4224",
  "jetstream_enabled": true
}
EOF
)")

# === Configure NATS Settings ===
SYSTEM_ID=$(echo "$SYSTEM_RESPONSE" | jq --raw-output .id)
OPERATOR_JWT=$(echo "$SYSTEM_RESPONSE" | jq --raw-output .operator_jwt)
SYSTEM_ACCOUNT=$(echo "$SYSTEM_RESPONSE" | jq --raw-output .operator_claims.nats.system_account)
SYSTEM_ACCOUNT_JWT=$(echo "$SYSTEM_RESPONSE" | jq --raw-output .system_account_jwt)
JETSTREAM_DOMAIN=$(echo "$SYSTEM_RESPONSE" | jq --raw-output .jetstream_domain)

JS_CONF=$(cat <<EOF
jetstream {
  store_dir: "./data/js"
  max_mem: 0
  max_file: 10GB
  domain: $JETSTREAM_DOMAIN
}

EOF
)

NATS_CONF=$(cat <<EOF
$JS_CONF

operator: $OPERATOR_JWT
system_account: $SYSTEM_ACCOUNT

resolver {
  dir: "./data/jwt"
  type: full
  allow_delete: true
  interval: "2m"
  timeout: "1.9s"
}

resolver_preload: {
  ${SYSTEM_ACCOUNT}: ${SYSTEM_ACCOUNT_JWT}
}
EOF
)

echo "$NATS_CONF" > shared.conf

request PATCH "/systems/$SYSTEM_ID/?test_connection=false" --data '{"connection_type":"Direct"}' >/dev/null

# === Start the NATS cluster ===
$COMPOSE_CMD up --detach --wait nats1 nats2 nats3

# === Test the NATS connection ===
request PATCH "/systems/$SYSTEM_ID/?test_connection=true" \
  --data "$(cat <<EOF | jq --compact-output
{
  "direct_connection_opts": {
    "override_urls": "",
    "tls_insecure_skip_verify": false,
    "tls_mode": "Auto"
  }
}
EOF
)" >/dev/null

# Wait until NATS system is connected to control plane
checkSystemState() {
  SYSTEM_STATE=$(request GET "/systems/$SYSTEM_ID" | jq --raw-output .state)
  if [ "$SYSTEM_STATE" != 'Connected' ]; then
    exit 1
  fi
}
retry_with_backoff checkSystemState || (rt=$?; red 'System failed to connect to NATS server' >&2; exit $rt)

# === Create a user and account ===
ACCOUNT_ID=$(request POST "/systems/$SYSTEM_ID/accounts" --data '{"name":"trial"}' | jq --raw-output .id)

SK_GROUP_ID=$(request GET "/accounts/${ACCOUNT_ID}/account-sk-groups/" | jq --raw-output '.items[0].id')

NATS_USER_ID=$(request POST "/accounts/${ACCOUNT_ID}/nats-users/" \
  --data "$(cat <<EOF | jq --compact-output
{
  "name": "trial",
  "sk_group_id": "${SK_GROUP_ID}",
  "jwt_expires_in_secs": 0
}
EOF
)" | jq --raw-output .id)

request POST "/nats-users/${NATS_USER_ID}/creds" > trial.creds

# === Setup HTTP Gateway ===

# === Create an account, user, and KV bucket ===
HTTP_GATEWAY_ACCOUNT_ID=$(request POST "/systems/$SYSTEM_ID/accounts" --data '{"name":"http-gateway"}' | jq --raw-output .id)

HTTP_GATEWAY_SK_GROUP_ID=$(request GET "/accounts/${HTTP_GATEWAY_ACCOUNT_ID}/account-sk-groups/" | jq --raw-output '.items[0].id')

HTTP_GATEWAY_NATS_USER_ID=$(request POST "/accounts/${HTTP_GATEWAY_ACCOUNT_ID}/nats-users/" \
  --data "$(cat <<EOF | jq --compact-output
{
  "name": "http-gateway",
  "sk_group_id": "${HTTP_GATEWAY_SK_GROUP_ID}",
  "jwt_expires_in_secs": 0
}
EOF
)" | jq --raw-output .id)

request POST "/nats-users/${HTTP_GATEWAY_NATS_USER_ID}/creds" > http-gateway.creds

createKVBucket() {
  request POST "/accounts/${HTTP_GATEWAY_ACCOUNT_ID}/jetstream/kv-buckets/" --data '{"bucket":"tokens"}' >/dev/null
}
retry_with_backoff "createKVBucket" || (rt=$?; red 'Failed to create KV bucket for HTTP Gateway account' >&2; exit $rt)

request PATCH "/systems/$SYSTEM_ID/platform-components/" \
  --data "$(
    cat <<EOF | jq --compact-output
{
  "type": "http_gateway",
  "enabled": true,
  "config": {
    "account": "${HTTP_GATEWAY_ACCOUNT_ID}",
    "token_bucket": "tokens",
    "url": "http://localhost:8081"
  }
}
EOF
)" >/dev/null

# Pre-pull with the engine CLI: `<engine> compose` may delegate to a provider
# (e.g. docker-compose) that does not share the engine's registry auth, so the
# authenticated `<engine> pull` must fetch this private image first.
$CONTAINER_ENGINE pull registry.synadia.io/http-gateway:latest
$COMPOSE_CMD up --detach --wait http-gateway

HTTP_GATEWAY_TOKEN=$(request POST "/nats-users/${HTTP_GATEWAY_NATS_USER_ID}/http-gw-token" | jq --raw-output .token)
echo "HTTP_GATEWAY_TOKEN=\"${HTTP_GATEWAY_TOKEN}\"" >> .env
bold '\nSaved HTTP_GATEWAY_TOKEN to .env\n'

start_nex_node() {
  # Generate a unique node seed for this Nex node
  NEX_NODE_SEED=$(nk -gen server)

  # Enable the workloads and catalog platform components and mint their tokens.
  # The catalog component requires a NUID catalog_id in its config.
  NEX_PLATFORM_TOKEN=$(get_platform_component_token "$SYSTEM_ID" workloads)
  NEX_CATALOG_ID=$(generate_nuid)
  NEX_CATALOG_TOKEN=$(get_platform_component_token "$SYSTEM_ID" catalog \
    "$(jq --compact-output --null-input --arg id "$NEX_CATALOG_ID" '{catalog_id: $id}')")

  # Enable workloads and connectors on the trial account so Nex can run them
  request PATCH "/accounts/${ACCOUNT_ID}/" \
    --data '{"connectors": true, "workloads": true}' >/dev/null
  bold '\nEnabled workloads and connectors on the trial account\n'

  # Wait until the account's JetStream is live before Nex starts.
  wait_for_account_jetstream() {
    local waited status
    for (( waited = 0; waited < 120; waited += 3 )); do
      status=$(curl \
        -H "Authorization: Bearer $ADMIN_TOKEN" \
        -H 'Accept: application/json' \
        --silent \
        --output /dev/null \
        --connect-timeout 30 \
        --write-out '%{http_code}' \
        "$BASE_URL/accounts/${ACCOUNT_ID}/jetstream/streams/")

      if [ "$status" -lt 400 ]; then
        bold '\nAccount JetStream is live.\n'
        return 0
      fi
      sleep 3
    done

    red "Account JetStream did not come up (last status: ${status})." >&2
    red 'Nex needs it for the catalog stream; not starting Nex.' >&2
    return 1
  }

  wait_for_account_jetstream

  # Render the real config from the template (jq overwrites the placeholders)
  jq \
    --arg node_seed "$NEX_NODE_SEED" \
    --arg platform_token "$NEX_PLATFORM_TOKEN" \
    --arg catalog_id "$NEX_CATALOG_ID" \
    --arg catalog_token "$NEX_CATALOG_TOKEN" \
    '.node_seed = $node_seed | .platform.token = $platform_token | .catalog.id = $catalog_id | .catalog.token = $catalog_token' \
    nex-ce.v1.config.json.template > nex-ce.config.json
  bold '\nRendered nex-ce.config.json from nex-ce.v1.config.json.template\n'

  # See the http-gateway pre-pull note above: fetch the private image with the
  # authenticated engine CLI before compose brings the service up. Set NEX_IMAGE
  # to run a local Nex image instead; start.sh then does not pull it.
  if [ -z "${NEX_IMAGE-}" ]; then
    $CONTAINER_ENGINE pull registry.synadia.io/nexce:0-podman
  fi
  $COMPOSE_CMD up --detach --wait nex

  count_nex_agents() {
    $COMPOSE_CMD logs nex 2>&1 | grep --count 'agent registered' || true
  }

  wait_for_nex_agents() {
    local restarts=3 waited seen

    for (( attempt = 0; attempt <= restarts; attempt++ )); do
      # Give the node up to 45s to register before deciding it is stuck.
      for (( waited = 0; waited < 45; waited += 5 )); do
        seen=$(count_nex_agents)
        if [ "$seen" -gt 0 ]; then
          bold '\nNex node started with agents registered.\n'
          return 0
        fi
        sleep 5
      done

      if [ "$attempt" -eq "$restarts" ]; then
        break
      fi

      bold "\nNex node has no agents yet; restarting it ($(( attempt + 1 ))/${restarts})...\n"
      $COMPOSE_CMD restart nex >/dev/null
    done

    red 'Nex node started without any agents.' >&2
    red 'Workloads and Connectors will not run. Check the logs:' >&2
    red "  $COMPOSE_CMD logs nex" >&2
    return 1
  }

  wait_for_nex_agents

  # Nex pulls connector images through the podman socket without registry
  # credentials, so the pull fails for private images. Pull every image in the
  # connector catalog here with the logged-in podman CLI instead. Nex seeds the
  # catalog on its first start. Always use podman, whatever the engine, because
  # Nex runs connectors with podman.
  pull_connector_images() {
    local connectors_url="localhost:8080/api/connectors/alpha/${ACCOUNT_ID}"
    local components='' images image waited

    connectors_get() {
      curl \
        -H "Authorization: Bearer $ADMIN_TOKEN" \
        -H 'Accept: application/json' \
        --silent \
        --fail \
        --connect-timeout 30 \
        "${connectors_url}$1"
    }

    for (( waited = 0; waited < 60; waited += 3 )); do
      components=$(connectors_get /components \
        | jq --raw-output '.items[] | .collection.id as $c | .id as $id | .versions[] | "\($c)/\($id)/\(.version)"' \
        2>/dev/null) || true
      if [ -n "$components" ]; then
        break
      fi
      sleep 3
    done

    if [ -z "$components" ]; then
      red 'Could not read the connector catalog; skipping the connector image pull.' >&2
      red 'Connectors with private images will fail to start until you pull them with podman.' >&2
      return 0
    fi

    images=$(while read -r component; do
      connectors_get "/components/${component}" | jq --raw-output '.start_request_schema.template.image // empty'
    done <<< "$components" | sort -u) || true

    bold '\nPulling connector images so Nex can start connectors...\n'
    while read -r image; do
      [ -n "$image" ] || continue
      if ! podman pull "$image"; then
        red "Failed to pull ${image}; connectors that use it will not start." >&2
        red "Run $(bold 'podman login registry.synadia.io'), then $(bold "podman pull ${image}")." >&2
      fi
    done <<< "$images"
  }

  pull_connector_images
}

print_done() {
  cat <<EOF
Done bootstrapping Synadia Platform, open the UI at $(link 'http://localhost:8080') and login with:

    username: $(bold 'admin')
    password: $(bold "$ADMIN_PASSWORD")

Check out the HTTP Gateway API documentation at $(link 'http://localhost:8081/api/')
EOF

  if [ -n "$copy_password" ]; then
    copy_to_clipboard "$ADMIN_PASSWORD"
    echo -e 'Copied admin password to the clipboard'
  fi
}
