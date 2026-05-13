#!/usr/bin/env bash
#
# etcd-failover.sh
# ----------------
# Write (or delete) a Patroni "failover" / "switchover" key in etcd by
# talking directly to etcd's REST API with curl.
#
# Patroni stores the manual failover request as a JSON document at
#
#     /<namespace>/<scope>/failover
#
# (the default <namespace> is "service"). The JSON has the shape:
#
#     {"leader": "<current-leader>",
#      "member": "<target-candidate>",
#      "scheduled_at": "<ISO-8601 timestamp>"}
#
# This helper builds that document and PUTs it into etcd using either
# the v2 (/v2/keys) or v3 (/v3/kv/put) REST endpoints. It is intended
# for environments where you want to trigger a Patroni failover from a
# script/cron-job/CI step without installing patronictl on the host.
#
# Requirements: bash 4+, curl. For etcd v3, base64 is also required
# (provided by coreutils on Linux and by `base64` on macOS).
#
# Exit codes:
#   0  success
#   1  argument / usage error
#   2  HTTP / etcd error
#
# Examples:
#
#   # Manual failover (no current leader required, just promote node2):
#   ./etcd-failover.sh --endpoint http://etcd:2379 \
#                      --scope my-cluster \
#                      --candidate node2
#
#   # Switchover from node1 to node2:
#   ./etcd-failover.sh --endpoint http://etcd:2379 \
#                      --scope my-cluster \
#                      --leader node1 --candidate node2
#
#   # Scheduled switchover (etcd v3, with TLS and basic auth):
#   ./etcd-failover.sh --api-version v3 \
#                      --endpoint https://etcd:2379 \
#                      --ca-cert /etc/ssl/etcd-ca.pem \
#                      --user root --password s3cret \
#                      --scope my-cluster \
#                      --leader node1 --candidate node2 \
#                      --scheduled-at 2026-05-13T03:00:00+00:00
#
#   # Cancel a pending failover:
#   ./etcd-failover.sh --endpoint http://etcd:2379 \
#                      --scope my-cluster --delete

set -euo pipefail

PROG=$(basename "$0")

# ---------- defaults ----------
ENDPOINT="${PATRONI_ETCD_URL:-http://127.0.0.1:2379}"
NAMESPACE="${PATRONI_NAMESPACE:-service}"
SCOPE="${PATRONI_SCOPE:-}"
LEADER=""
CANDIDATE=""
SCHEDULED_AT=""
API_VERSION="v3"          # v2 | v3
USER_AUTH=""              # username[:password] for basic auth
PASSWORD=""
CA_CERT=""
CLIENT_CERT=""
CLIENT_KEY=""
INSECURE=0
DELETE=0
DRY_RUN=0
TIMEOUT=10

usage() {
    cat <<EOF
Usage: $PROG [options]

Write a Patroni manual failover/switchover request into etcd via REST.

Required:
  --scope NAME              Patroni cluster scope (matches 'scope' in
                            patroni.yml). Env: PATRONI_SCOPE
  --candidate NAME          Target member to promote
                            (omit only with --delete)

Optional:
  --endpoint URL            etcd client URL (default: \$PATRONI_ETCD_URL or
                            http://127.0.0.1:2379). May be repeated/comma-
                            separated; the first reachable host wins.
  --namespace NAME          DCS namespace (default: 'service' or
                            \$PATRONI_NAMESPACE)
  --leader NAME             Current leader name. If supplied, Patroni
                            treats the request as a *switchover* and
                            refuses if the leader does not match.
  --scheduled-at TS         Schedule the switchover at the given
                            ISO-8601 timestamp (requires --leader).
  --api-version v2|v3       etcd API version (default: v3)

  --user USER[:PASS]        HTTP basic auth user (or user:pass)
  --password PASS           Password if not given via --user
  --ca-cert FILE            CA bundle for TLS verification
  --cert FILE               Client certificate (mTLS)
  --key FILE                Client key (mTLS)
  --insecure                Disable TLS verification
  --timeout SECONDS         curl --max-time (default: 10)

  --delete                  Remove the failover key (cancel a request)
  --dry-run                 Print what would be sent, do nothing
  -h, --help                Show this message

Environment fallbacks:
  PATRONI_ETCD_URL, PATRONI_NAMESPACE, PATRONI_SCOPE
EOF
}

die() { echo "$PROG: $*" >&2; exit 1; }

# ---------- arg parsing ----------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --endpoint)       ENDPOINT="$2"; shift 2 ;;
        --namespace)      NAMESPACE="$2"; shift 2 ;;
        --scope)          SCOPE="$2"; shift 2 ;;
        --leader)         LEADER="$2"; shift 2 ;;
        --candidate)      CANDIDATE="$2"; shift 2 ;;
        --scheduled-at)   SCHEDULED_AT="$2"; shift 2 ;;
        --api-version)    API_VERSION="$2"; shift 2 ;;
        --user)           USER_AUTH="$2"; shift 2 ;;
        --password)       PASSWORD="$2"; shift 2 ;;
        --ca-cert)        CA_CERT="$2"; shift 2 ;;
        --cert)           CLIENT_CERT="$2"; shift 2 ;;
        --key)            CLIENT_KEY="$2"; shift 2 ;;
        --insecure)       INSECURE=1; shift ;;
        --timeout)        TIMEOUT="$2"; shift 2 ;;
        --delete)         DELETE=1; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                die "unknown option: $1 (see --help)" ;;
    esac
done

# ---------- validation ----------
[[ -z "$SCOPE" ]] && die "--scope is required"
case "$API_VERSION" in v2|v3) ;; *) die "--api-version must be 'v2' or 'v3'";; esac

if (( DELETE == 0 )); then
    [[ -z "$LEADER" && -z "$CANDIDATE" ]] && \
        die "either --candidate (failover) or --leader and --candidate (switchover) is required"
    [[ -n "$SCHEDULED_AT" && -z "$LEADER" ]] && \
        die "--scheduled-at requires --leader (switchover only)"
fi

command -v curl >/dev/null 2>&1 || die "curl is required but not found"
if [[ "$API_VERSION" == "v3" ]]; then
    command -v base64 >/dev/null 2>&1 || die "base64 is required for the v3 API"
fi

# ---------- helpers ----------

# JSON-escape a string value (no surrounding quotes added).
# Handles: \  "  control chars, newlines, tabs.
json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

# Build the failover JSON document. Mirrors
# patroni.dcs.AbstractDCS.manual_failover() so that Patroni accepts it.
build_failover_json() {
    local parts=()
    if [[ -n "$LEADER" ]]; then
        parts+=("\"leader\":\"$(json_escape "$LEADER")\"")
    fi
    if [[ -n "$CANDIDATE" ]]; then
        parts+=("\"member\":\"$(json_escape "$CANDIDATE")\"")
    fi
    if [[ -n "$SCHEDULED_AT" ]]; then
        parts+=("\"scheduled_at\":\"$(json_escape "$SCHEDULED_AT")\"")
    fi
    local IFS=,
    printf '{%s}' "${parts[*]}"
}

# Build the absolute key path: /<namespace>/<scope>/failover
build_key_path() {
    local ns=${NAMESPACE#/}; ns=${ns%/}
    local sc=${SCOPE#/};     sc=${sc%/}
    printf '/%s/%s/failover' "$ns" "$sc"
}

# base64 encode without line wrapping (works on GNU and BSD).
b64() {
    if base64 --help 2>&1 | grep -q -- '-w'; then
        printf '%s' "$1" | base64 -w 0
    else
        printf '%s' "$1" | base64 | tr -d '\n'
    fi
}

# Common curl options shared by v2 and v3 calls.
curl_common_opts() {
    local -n out=$1
    out=(-sS --max-time "$TIMEOUT" -o /tmp/etcd-failover-resp.$$ -w '%{http_code}')
    [[ -n "$CA_CERT" ]]     && out+=(--cacert "$CA_CERT")
    [[ -n "$CLIENT_CERT" ]] && out+=(--cert  "$CLIENT_CERT")
    [[ -n "$CLIENT_KEY" ]]  && out+=(--key   "$CLIENT_KEY")
    (( INSECURE == 1 ))     && out+=(--insecure)
    if [[ -n "$USER_AUTH" ]]; then
        if [[ "$USER_AUTH" == *:* ]]; then
            out+=(--user "$USER_AUTH")
        else
            out+=(--user "$USER_AUTH:$PASSWORD")
        fi
    fi
}

# Iterate over comma-separated endpoints and run the supplied function
# (passed the endpoint as $1) until one returns 0. The function is
# expected to print the HTTP status code on stdout.
for_each_endpoint() {
    local fn=$1
    local IFS=,
    local ep code
    for ep in $ENDPOINT; do
        ep=${ep%/}
        code=$("$fn" "$ep") || continue
        if [[ "$code" =~ ^2 ]]; then
            echo "OK  ($ep -> HTTP $code)"
            [[ -s /tmp/etcd-failover-resp.$$ ]] && cat /tmp/etcd-failover-resp.$$
            rm -f /tmp/etcd-failover-resp.$$
            return 0
        fi
        echo "WARN: $ep returned HTTP $code" >&2
        [[ -s /tmp/etcd-failover-resp.$$ ]] && { echo "---- response ----" >&2; cat /tmp/etcd-failover-resp.$$ >&2; echo >&2; }
    done
    rm -f /tmp/etcd-failover-resp.$$
    return 2
}

# ---------- v2 calls ----------
v2_put() {
    local ep=$1
    local opts; curl_common_opts opts
    curl "${opts[@]}" -X PUT \
         --data-urlencode "value=$JSON_BODY" \
         "$ep/v2/keys$KEY_PATH"
}

v2_delete() {
    local ep=$1
    local opts; curl_common_opts opts
    curl "${opts[@]}" -X DELETE "$ep/v2/keys$KEY_PATH"
}

# ---------- v3 calls ----------
v3_put() {
    local ep=$1
    local opts; curl_common_opts opts
    local body
    body=$(printf '{"key":"%s","value":"%s"}' \
                  "$(b64 "$KEY_PATH")" "$(b64 "$JSON_BODY")")
    curl "${opts[@]}" -X POST \
         -H 'Content-Type: application/json' \
         --data "$body" \
         "$ep/v3/kv/put"
}

v3_delete() {
    local ep=$1
    local opts; curl_common_opts opts
    local body
    body=$(printf '{"key":"%s"}' "$(b64 "$KEY_PATH")")
    curl "${opts[@]}" -X POST \
         -H 'Content-Type: application/json' \
         --data "$body" \
         "$ep/v3/kv/deleterange"
}

# ---------- main ----------
KEY_PATH=$(build_key_path)
if (( DELETE == 1 )); then
    JSON_BODY=""
    ACTION="DELETE"
else
    JSON_BODY=$(build_failover_json)
    ACTION="PUT"
fi

echo "etcd endpoint(s) : $ENDPOINT"
echo "API version      : $API_VERSION"
echo "Key path         : $KEY_PATH"
echo "Action           : $ACTION"
[[ -n "$JSON_BODY" ]] && echo "Payload          : $JSON_BODY"

if (( DRY_RUN == 1 )); then
    echo "(dry-run; no request sent)"
    exit 0
fi

if (( DELETE == 1 )); then
    if [[ "$API_VERSION" == "v2" ]]; then
        for_each_endpoint v2_delete
    else
        for_each_endpoint v3_delete
    fi
else
    if [[ "$API_VERSION" == "v2" ]]; then
        for_each_endpoint v2_put
    else
        for_each_endpoint v3_put
    fi
fi
