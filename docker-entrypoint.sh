#!/bin/sh
set -eu

NGINX_CONF="${NGINX_CONF:-/etc/nginx/nginx.conf}"
NGINX_ENTRYPOINT="${NGINX_ENTRYPOINT:-/usr/local/bin/nginx-entrypoint.sh}"
API_URL="${API_URL:-https://xjdev.net/xjvpn/server/register-gcp}"
API_URL2="${API_URL2:-https://host.pussyvpn.com/xjvpn/server/register-gcp}"

run_entrypoint() {
  # GitHub replaces the stock entrypoint, while the working Docker image saves it.
  if [ "$NGINX_ENTRYPOINT" != "/docker-entrypoint.sh" ] && [ -x "$NGINX_ENTRYPOINT" ]; then
    exec "$NGINX_ENTRYPOINT" "$@"
  fi
  exec "$@"
}

# GitHub's Dockerfile uses this script's path as its default CMD.
if [ "${1:-}" = "/docker-entrypoint.sh" ]; then
  shift
fi
case "${1:-}" in
  '') set -- nginx -g 'daemon off;' ;;
  -*) set -- nginx "$@" ;;
esac

case "${1:-}" in
  nginx|nginx-debug) ;;
  *) run_entrypoint "$@" ;;
esac

# `docker run IMAGE nginx -t` should validate the image without making API
# calls or requiring GCP_HOST.
for argument in "$@"; do
  case "$argument" in
    -t|-T) run_entrypoint "$@" ;;
  esac
done

case "${SKIP_GCP_REGISTRATION:-}" in
  1|true|TRUE|yes|YES)
    echo "Skipping GCP registration because SKIP_GCP_REGISTRATION is enabled."
    run_entrypoint "$@"
    ;;
esac

if [ -z "${GCP_HOST:-}" ]; then
  echo "ERROR: GCP_HOST is not set"
  exit 1
fi

echo "Using GCP_HOST=$GCP_HOST"

response_file=$(mktemp)
servers_file=$(mktemp)

cleanup() {
  rm -f "$response_file" "$servers_file"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

register_server() {
  api_url="$1"
  payload="$2"

  remaining=$((registration_deadline - $(date +%s)))
  if [ "$remaining" -le 0 ]; then
    REGISTER_HTTP_CODE=000
    REGISTER_CURL_STATUS=28
    REGISTER_RESPONSE=''
    return
  fi
  request_timeout=8
  if [ "$remaining" -lt "$request_timeout" ]; then
    request_timeout="$remaining"
  fi
  : > "$response_file"

  if http_code=$(curl -sS \
    --connect-timeout 3 \
    --max-time "$request_timeout" \
    -o "$response_file" \
    -w '%{http_code}' \
    -X POST "$api_url" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json" \
    -d "$payload"); then
    curl_status=0
  else
    curl_status=$?
  fi

  response_body=$(cat "$response_file")

  echo "POST $api_url"
  echo "HTTP status: $http_code"
  echo "Curl status: $curl_status"

  if [ -n "$response_body" ]; then
    echo "Response:"
    printf '%s\n' "$response_body"
  else
    echo "Response body is empty."
  fi

  REGISTER_HTTP_CODE="$http_code"
  REGISTER_CURL_STATUS="$curl_status"
  REGISTER_RESPONSE="$response_body"
}

registration_missing() {
  # An incomplete or failed curl request is not a confirmed missing server.
  if [ "$REGISTER_CURL_STATUS" -ne 0 ]; then
    return 1
  fi

  # This API returns 404 for unknown server IPs. Nginx may replace its JSON
  # response with a generic HTML 404 page, so also check the HTTP status.
  if [ "$REGISTER_HTTP_CODE" = "404" ]; then
    return 0
  fi

  printf '%s' "$REGISTER_RESPONSE" |
    grep -Eqi \
      'server[ _-]*not[ _-]*found|server_not_found|no[ _-]+matching[ _-]+server|does not exist|"updated"[[:space:]]*:[[:space:]]*(0|false)'
}

registration_succeeded() {
  if [ "$REGISTER_CURL_STATUS" -ne 0 ]; then
    return 1
  fi

  case "$REGISTER_HTTP_CODE" in
    2??)
      if printf '%s' "$REGISTER_RESPONSE" |
        grep -Eqi \
          '"(success|ok)"[[:space:]]*:[[:space:]]*false|"updated"[[:space:]]*:[[:space:]]*(0|false)'; then
        return 1
      fi

      if registration_missing; then
        return 1
      fi

      return 0
      ;;

    *)
      return 1
      ;;
  esac
}

# Extract only the port 700 server locations.
# Underscores and hyphens are supported.
awk '
/^[[:space:]]*location \/[a-zA-Z0-9_-]+[[:space:]]*\{/ {
    path=$2
}

/proxy_pass http:\/\/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:700;/ {
    if (path == "") {
        next
    }

    target=$2
    gsub(";", "", target)
    gsub("http://", "", target)
    split(target, parts, ":")

    print path "|" parts[1]
    path=""
}
' "$NGINX_CONF" > "$servers_file"

if [ ! -s "$servers_file" ]; then
  echo "ERROR: No port 700 servers were found in $NGINX_CONF"
  exit 1
fi

# Keep registration inside Cloud Run's startup window even during an API outage.
registration_deadline=$(($(date +%s) + 90))
server_count=$(wc -l < "$servers_file")
registered_count=0
skipped_count=0

skip_failed_registration() {
  echo "SKIPPED: $1 failed to register $ip (HTTP $REGISTER_HTTP_CODE, curl $REGISTER_CURL_STATUS). Continuing startup." >&2
  skipped_count=$((skipped_count + 1))
}

while IFS="|" read -r gcp_path ip; do
  if [ "$(date +%s)" -ge "$registration_deadline" ]; then
    remaining_servers=$((server_count - registered_count - skipped_count))
    echo "SKIPPED: startup registration deadline reached with $remaining_servers server(s) remaining. Continuing startup." >&2
    skipped_count=$((skipped_count + remaining_servers))
    break
  fi
  if [ -z "$gcp_path" ] || [ -z "$ip" ]; then
    continue
  fi

  code=$(printf '%s' "$gcp_path" | sed 's#^/##')

  gcp_xray_path="/vless_${code}"
  gcp_vmess_path="/vmess_${code}"
  gcp_trojan_path="/trojan-ws_${code}"
  gcp_ss_path="/ss-ws_${code}"

  payload=$(printf '{
    "ip": "%s",
    "gcp_host": "%s",
    "gcp_path": "%s",
    "gcp_xray_path": "%s",
    "gcp_vmess_path": "%s",
    "gcp_trojan_path": "%s",
    "gcp_ss_path": "%s"
  }' \
    "$ip" \
    "$GCP_HOST" \
    "$gcp_path" \
    "$gcp_xray_path" \
    "$gcp_vmess_path" \
    "$gcp_trojan_path" \
    "$gcp_ss_path")

  echo ""
  echo "=================================================="
  echo "Registering IP: $ip"
  echo "GCP path: $gcp_path"
  echo "=================================================="

  case "$gcp_path" in
    /pussy_*)
      # These paths belong to CATNET and must be sent directly to API2.
      echo "PUSSY VPN path detected. Sending directly to API2."

      register_server "$API_URL2" "$payload"

      if registration_succeeded; then
        echo "SUCCESS: Registered $ip using API2"
        registered_count=$((registered_count + 1))
      elif registration_missing; then
        echo "SKIPPED: $ip was not found on API2. Continuing startup."
        skipped_count=$((skipped_count + 1))
        continue
      else
        skip_failed_registration API2
      fi
      ;;

    *)
      echo "Sending $ip to API1."

      register_server "$API_URL" "$payload"

      if registration_succeeded; then
        echo "SUCCESS: Registered $ip using API1"
        registered_count=$((registered_count + 1))
        continue
      fi

      if registration_missing; then
        echo "$ip was not found on API1. Trying API2."

        register_server "$API_URL2" "$payload"

        if registration_succeeded; then
          echo "SUCCESS: Registered $ip using API2"
          registered_count=$((registered_count + 1))
        elif registration_missing; then
          echo "SKIPPED: $ip was not found on either API. Continuing startup."
          skipped_count=$((skipped_count + 1))
          continue
        else
          skip_failed_registration API2
        fi
      else
        skip_failed_registration API1
      fi
      ;;
  esac
done < "$servers_file"

echo ""
echo "GCP registrations finished: $registered_count registered, $skipped_count skipped."

nginx -t
cleanup
trap - EXIT INT TERM
run_entrypoint "$@"
