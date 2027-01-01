#!/usr/bin/env bash
# Zero-dependency Cloudflare DNS / Origin Rules helper & single-request CDN verifier
# Part of ashkorehennessy/v2ray-agent (skills/cdn-proxy-fronting)

set -euo pipefail

CF_API_BASE="${CF_API_BASE:-https://api.cloudflare.com/client/v4}"
SCRIPT_VERSION="0.1.0"

EXIT_OK=0
EXIT_USAGE=2
EXIT_API=3
EXIT_NOT_FOUND=4
EXIT_NET=5

json_ok() {
    local cmd="$1"
    local data_json="$2"
    jq -n --arg cmd "$cmd" --argjson data "$data_json" \
        '{ok: true, command: $cmd, data: $data}'
}

json_err() {
    local cmd="$1"
    local code="$2"
    local msg="$3"
    local exit_code="${4:-$EXIT_API}"
    jq -n --arg cmd "$cmd" --arg code "$code" --arg msg "$msg" \
        '{ok: false, command: $cmd, error: {code: $code, message: $msg}}'
    exit "$exit_code"
}

require_deps() {
    local dep
    for dep in curl jq; do
        if ! command -v "$dep" >/dev/null 2>&1; then
            json_err "${CURRENT_CMD:-init}" "ERR_MISSING_DEP" "Required command not found: $dep" "$EXIT_USAGE"
        fi
    done
}

require_cf_token() {
    CF_AUTH_TOKEN="${CF_Token:-${CLOUDFLARE_API_TOKEN:-}}"
    if [[ -z "$CF_AUTH_TOKEN" ]]; then
        json_err "${CURRENT_CMD:-cf}" "ERR_NO_TOKEN" \
            "CF_Token (or CLOUDFLARE_API_TOKEN) is not set. Source ~/.cf_token before running." "$EXIT_USAGE"
    fi
}

cf_api() {
    local method="$1"
    local path="$2"
    local body="${3:-}"
    local url="${CF_API_BASE}${path}"
    local resp

    if [[ -n "$body" ]]; then
        resp="$(curl -sS -X "$method" "$url" \
            -H "Authorization: Bearer ${CF_AUTH_TOKEN}" \
            -H "Content-Type: application/json" \
            --data "$body")" || return 1
    else
        resp="$(curl -sS -X "$method" "$url" \
            -H "Authorization: Bearer ${CF_AUTH_TOKEN}" \
            -H "Content-Type: application/json")" || return 1
    fi
    printf '%s' "$resp"
}

cf_assert_success() {
    local resp="$1"
    local context="$2"
    if ! printf '%s' "$resp" | jq -e '.success == true' >/dev/null 2>&1; then
        local err_msg
        err_msg="$(printf '%s' "$resp" | jq -r '(.errors // []) | map("\(.code // "?"): \(.message // "unknown")") | join("; ")' 2>/dev/null || echo "Invalid API response")"
        json_err "${CURRENT_CMD:-cf}" "ERR_CF_API" "${context}: ${err_msg:-unknown error}" "$EXIT_API"
    fi
}

resolve_zone_id() {
    local zone="$1"
    local resp
    resp="$(cf_api GET "/zones?name=${zone}")" || \
        json_err "$CURRENT_CMD" "ERR_NETWORK" "Failed to query Cloudflare zones API" "$EXIT_NET"
    cf_assert_success "$resp" "List zone ${zone}"

    local zone_id
    zone_id="$(printf '%s' "$resp" | jq -r '.result[0].id // empty')"
    if [[ -z "$zone_id" ]]; then
        json_err "$CURRENT_CMD" "ERR_ZONE_NOT_FOUND" "Zone not found or not accessible by token: ${zone}" "$EXIT_NOT_FOUND"
    fi
    printf '%s' "$zone_id"
}

cmd_zone_info() {
    CURRENT_CMD="zone-info"
    local zone=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --zone) zone="${2:-}"; shift 2 ;;
            *) json_err "$CURRENT_CMD" "ERR_BAD_ARG" "Unknown argument: $1" "$EXIT_USAGE" ;;
        esac
    done
    [[ -n "$zone" ]] || json_err "$CURRENT_CMD" "ERR_MISSING_ARG" "--zone is required" "$EXIT_USAGE"

    require_deps
    require_cf_token

    local zone_id
    zone_id="$(resolve_zone_id "$zone")"

    local ssl_resp h2_resp ws_resp
    ssl_resp="$(cf_api GET "/zones/${zone_id}/settings/ssl")" || ssl_resp='{}'
    h2_resp="$(cf_api GET "/zones/${zone_id}/settings/http2")" || h2_resp='{}'
    ws_resp="$(cf_api GET "/zones/${zone_id}/settings/websockets")" || ws_resp='{}'

    local ssl_val h2_val ws_val
    ssl_val="$(printf '%s' "$ssl_resp" | jq -r 'if .success == true then .result.value else "unreadable" end' 2>/dev/null || echo "unreadable")"
    h2_val="$(printf '%s' "$h2_resp" | jq -r 'if .success == true then .result.value else "unreadable" end' 2>/dev/null || echo "unreadable")"
    ws_val="$(printf '%s' "$ws_resp" | jq -r 'if .success == true then .result.value else "unreadable" end' 2>/dev/null || echo "unreadable")"

    local data
    data="$(jq -n \
        --arg zone "$zone" \
        --arg zone_id "$zone_id" \
        --arg ssl "$ssl_val" \
        --arg http2 "$h2_val" \
        --arg websockets "$ws_val" \
        '{zone: $zone, zone_id: $zone_id, settings: {ssl: $ssl, http2: $http2, websockets: $websockets}}')"
    json_ok "$CURRENT_CMD" "$data"
}

cmd_dns_upsert() {
    CURRENT_CMD="dns-upsert"
    local zone="" name="" rtype="" content="" proxied="false" ttl="1" dry_run="false"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --zone) zone="${2:-}"; shift 2 ;;
            --name) name="${2:-}"; shift 2 ;;
            --type) rtype="${2:-}"; shift 2 ;;
            --content) content="${2:-}"; shift 2 ;;
            --proxied) proxied="${2:-}"; shift 2 ;;
            --ttl) ttl="${2:-}"; shift 2 ;;
            --dry-run) dry_run="true"; shift ;;
            *) json_err "$CURRENT_CMD" "ERR_BAD_ARG" "Unknown argument: $1" "$EXIT_USAGE" ;;
        esac
    done

    [[ -n "$zone" && -n "$name" && -n "$rtype" && -n "$content" ]] || \
        json_err "$CURRENT_CMD" "ERR_MISSING_ARG" "--zone, --name, --type, and --content are required" "$EXIT_USAGE"

    case "$rtype" in
        A|AAAA|CNAME) ;;
        *) json_err "$CURRENT_CMD" "ERR_BAD_ARG" "--type must be A, AAAA, or CNAME" "$EXIT_USAGE" ;;
    esac
    case "$proxied" in
        true|false) ;;
        *) json_err "$CURRENT_CMD" "ERR_BAD_ARG" "--proxied must be true or false" "$EXIT_USAGE" ;;
    esac
    [[ "$ttl" =~ ^[0-9]+$ ]] || json_err "$CURRENT_CMD" "ERR_BAD_ARG" "--ttl must be an integer" "$EXIT_USAGE"

    require_deps
    require_cf_token

    local zone_id
    zone_id="$(resolve_zone_id "$zone")"

    local list_resp existing_id
    list_resp="$(cf_api GET "/zones/${zone_id}/dns_records?type=${rtype}&name=${name}")" || \
        json_err "$CURRENT_CMD" "ERR_NETWORK" "Failed to query DNS records" "$EXIT_NET"
    cf_assert_success "$list_resp" "Query DNS ${name}"
    existing_id="$(printf '%s' "$list_resp" | jq -r '.result[0].id // empty')"

    local payload
    payload="$(jq -n \
        --arg type "$rtype" \
        --arg name "$name" \
        --arg content "$content" \
        --argjson proxied "$proxied" \
        --argjson ttl "$ttl" \
        '{type: $type, name: $name, content: $content, proxied: $proxied, ttl: $ttl}')"

    local action="created"
    [[ -n "$existing_id" ]] && action="updated"

    if [[ "$dry_run" == "true" ]]; then
        local data
        data="$(jq -n \
            --arg zone "$zone" \
            --arg zone_id "$zone_id" \
            --arg action "would_${action%d}" \
            --arg existing_id "$existing_id" \
            --argjson record "$payload" \
            '{dry_run: true, zone: $zone, zone_id: $zone_id, action: $action, existing_record_id: (if $existing_id == "" then null else $existing_id end), record: $record}')"
        json_ok "$CURRENT_CMD" "$data"
        return 0
    fi

    local write_resp
    if [[ -n "$existing_id" ]]; then
        write_resp="$(cf_api PUT "/zones/${zone_id}/dns_records/${existing_id}" "$payload")" || \
            json_err "$CURRENT_CMD" "ERR_NETWORK" "Failed to update DNS record" "$EXIT_NET"
        cf_assert_success "$write_resp" "Update DNS ${name}"
    else
        write_resp="$(cf_api POST "/zones/${zone_id}/dns_records" "$payload")" || \
            json_err "$CURRENT_CMD" "ERR_NETWORK" "Failed to create DNS record" "$EXIT_NET"
        cf_assert_success "$write_resp" "Create DNS ${name}"
    fi

    local data
    data="$(printf '%s' "$write_resp" | jq \
        --arg zone "$zone" \
        --arg zone_id "$zone_id" \
        --arg action "$action" \
        '{dry_run: false, zone: $zone, zone_id: $zone_id, action: $action, record: {id: .result.id, type: .result.type, name: .result.name, content: .result.content, proxied: .result.proxied, ttl: .result.ttl}}')"
    json_ok "$CURRENT_CMD" "$data"
}

# Cloudflare's edge only accepts fixed HTTPS ports (443, 2053, 2083, 2087, 2096, 8443)
# and proxies to the same port on origin by default. Origin Rules rewrite the origin port
# to arbitrary NAT ports (e.g. 11451/11454), optionally split by URI path prefix on one hostname.
cmd_origin_rule_upsert() {
    CURRENT_CMD="origin-rule-upsert"
    local zone="" host="" origin_port="" path_prefix="" desc="" dry_run="false"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --zone) zone="${2:-}"; shift 2 ;;
            --host) host="${2:-}"; shift 2 ;;
            --origin-port) origin_port="${2:-}"; shift 2 ;;
            --path-prefix) path_prefix="${2:-}"; shift 2 ;;
            --description) desc="${2:-}"; shift 2 ;;
            --dry-run) dry_run="true"; shift ;;
            *) json_err "$CURRENT_CMD" "ERR_BAD_ARG" "Unknown argument: $1" "$EXIT_USAGE" ;;
        esac
    done

    [[ -n "$zone" && -n "$host" && -n "$origin_port" ]] || \
        json_err "$CURRENT_CMD" "ERR_MISSING_ARG" "--zone, --host, and --origin-port are required" "$EXIT_USAGE"
    if ! [[ "$origin_port" =~ ^[0-9]+$ ]] || (( origin_port < 1 || origin_port > 65535 )); then
        json_err "$CURRENT_CMD" "ERR_BAD_ARG" "--origin-port must be 1..65535" "$EXIT_USAGE"
    fi
    if [[ -n "$path_prefix" && "$path_prefix" != /* ]]; then
        path_prefix="/${path_prefix}"
    fi
    if [[ -z "$desc" ]]; then
        desc="Origin port ${origin_port} for ${host}${path_prefix}"
    fi

    require_deps
    require_cf_token

    local zone_id
    zone_id="$(resolve_zone_id "$zone")"

    local expr
    if [[ -n "$path_prefix" ]]; then
        expr="(http.host eq \"${host}\" and starts_with(http.request.uri.path, \"${path_prefix}\"))"
    else
        expr="(http.host eq \"${host}\")"
    fi
    local target_rule
    target_rule="$(jq -n \
        --arg desc "$desc" \
        --arg expr "$expr" \
        --argjson port "$origin_port" \
        '{action: "route", description: $desc, enabled: true, expression: $expr, action_parameters: {origin: {port: $port}}}')"

    local get_resp existing_rules="[]" existing_desc="Origin rules"
    get_resp="$(cf_api GET "/zones/${zone_id}/rulesets/phases/http_request_origin/entrypoint")" || \
        json_err "$CURRENT_CMD" "ERR_NETWORK" "Failed to query origin ruleset" "$EXIT_NET"

    if printf '%s' "$get_resp" | jq -e '.success == true' >/dev/null 2>&1; then
        existing_desc="$(printf '%s' "$get_resp" | jq -r '.result.description // "Origin rules"')"
        existing_rules="$(printf '%s' "$get_resp" | jq '[(.result.rules // [])[] | del(.id, .version, .last_updated, .ref)]')"
    else
        # 10003 / 404 means no entrypoint ruleset exists yet; any other error should fail
        local is_missing
        is_missing="$(printf '%s' "$get_resp" | jq -r '((.errors // []) | any(.code == 10003 or ((.message // "") | test("could not find|not found"; "i"))))' 2>/dev/null || echo "false")"
        if [[ "$is_missing" != "true" ]]; then
            cf_assert_success "$get_resp" "Read origin ruleset"
        fi
    fi

    local matched action="created" merged_rules
    matched="$(printf '%s' "$existing_rules" | jq --arg expr "$expr" 'any(.[]; .expression == $expr)')"
    if [[ "$matched" == "true" ]]; then
        action="updated"
        merged_rules="$(printf '%s' "$existing_rules" | jq --arg expr "$expr" --argjson rule "$target_rule" \
            'map(if .expression == $expr then $rule else . end)')"
    else
        merged_rules="$(printf '%s' "$existing_rules" | jq --argjson rule "$target_rule" '. + [$rule]')"
    fi

    local put_payload total_rules
    put_payload="$(jq -n --arg desc "$existing_desc" --argjson rules "$merged_rules" \
        '{description: $desc, rules: $rules}')"
    total_rules="$(printf '%s' "$merged_rules" | jq 'length')"

    if [[ "$dry_run" == "true" ]]; then
        local data
        data="$(jq -n \
            --arg zone "$zone" \
            --arg zone_id "$zone_id" \
            --arg action "would_${action%d}" \
            --argjson total_rules "$total_rules" \
            --argjson rule "$target_rule" \
            '{dry_run: true, zone: $zone, zone_id: $zone_id, action: $action, total_rules: $total_rules, rule: $rule}')"
        json_ok "$CURRENT_CMD" "$data"
        return 0
    fi

    local put_resp
    put_resp="$(cf_api PUT "/zones/${zone_id}/rulesets/phases/http_request_origin/entrypoint" "$put_payload")" || \
        json_err "$CURRENT_CMD" "ERR_NETWORK" "Failed to update origin ruleset" "$EXIT_NET"
    cf_assert_success "$put_resp" "Upsert origin rule for ${host}"

    local data
    data="$(printf '%s' "$put_resp" | jq \
        --arg zone "$zone" \
        --arg zone_id "$zone_id" \
        --arg action "$action" \
        --argjson rule "$target_rule" \
        '{dry_run: false, zone: $zone, zone_id: $zone_id, action: $action, ruleset_id: .result.id, total_rules: ((.result.rules // []) | length), rule: $rule}')"
    json_ok "$CURRENT_CMD" "$data"
}

verify_http_endpoint() {
    local mode="$1"
    local target_host="$2"
    local req_path="$3"
    local connect_host="$4"
    local max_time="$5"

    [[ "$req_path" == /* ]] || req_path="/${req_path}"
    local url="https://${target_host}${req_path}"
    local -a curl_args=(-sS -D - -o /dev/null --http2 --max-time "$max_time")
    if [[ -n "$connect_host" ]]; then
        curl_args+=(--connect-to "${target_host}:443:${connect_host}:443")
    fi

    local raw_headers
    if ! raw_headers="$(curl "${curl_args[@]}" "$url" 2>&1)"; then
        json_err "$CURRENT_CMD" "ERR_VERIFY_FAILED" "Single-request probe failed: ${raw_headers}" "$EXIT_NET"
    fi

    local status_line http_code cf_pop x_cache cf_ray server_hdr
    status_line="$(printf '%s\n' "$raw_headers" | tr -d '\r' | awk '/^HTTP\//{line=$0} END{print line}')"
    http_code="$(printf '%s' "$status_line" | awk '{print $2}')"
    cf_pop="$(printf '%s\n' "$raw_headers" | tr -d '\r' | awk 'BEGIN{IGNORECASE=1} /^x-amz-cf-pop:/{sub(/^[^:]*:[ \t]*/,""); print; exit}')"
    x_cache="$(printf '%s\n' "$raw_headers" | tr -d '\r' | awk 'BEGIN{IGNORECASE=1} /^x-cache:/{sub(/^[^:]*:[ \t]*/,""); print; exit}')"
    cf_ray="$(printf '%s\n' "$raw_headers" | tr -d '\r' | awk 'BEGIN{IGNORECASE=1} /^cf-ray:/{sub(/^[^:]*:[ \t]*/,""); print; exit}')"
    server_hdr="$(printf '%s\n' "$raw_headers" | tr -d '\r' | awk 'BEGIN{IGNORECASE=1} /^server:/{sub(/^[^:]*:[ \t]*/,""); print; exit}')"

    local data
    data="$(jq -n \
        --arg mode "$mode" \
        --arg url "$url" \
        --arg connect_host "$connect_host" \
        --arg status_line "$status_line" \
        --arg http_code "$http_code" \
        --arg cf_pop "$cf_pop" \
        --arg x_cache "$x_cache" \
        --arg cf_ray "$cf_ray" \
        --arg server "$server_hdr" \
        '{
            mode: $mode,
            url: $url,
            connect_host: (if $connect_host == "" then null else $connect_host end),
            status_line: $status_line,
            http_status: ($http_code | tonumber? // null),
            x_amz_cf_pop: (if $cf_pop == "" then null else $cf_pop end),
            x_cache: (if $x_cache == "" then null else $x_cache end),
            cf_ray: (if $cf_ray == "" then null else $cf_ray end),
            server: (if $server == "" then null else $server end)
        }')"
    json_ok "$CURRENT_CMD" "$data"
}

cmd_verify_cloudfront() {
    CURRENT_CMD="verify-cloudfront"
    local dist="" path="/" resolve_host="" max_time="8"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dist) dist="${2:-}"; shift 2 ;;
            --path) path="${2:-}"; shift 2 ;;
            --resolve-host) resolve_host="${2:-}"; shift 2 ;;
            --max-time) max_time="${2:-}"; shift 2 ;;
            *) json_err "$CURRENT_CMD" "ERR_BAD_ARG" "Unknown argument: $1" "$EXIT_USAGE" ;;
        esac
    done
    [[ -n "$dist" ]] || json_err "$CURRENT_CMD" "ERR_MISSING_ARG" "--dist is required" "$EXIT_USAGE"
    require_deps
    verify_http_endpoint "cloudfront" "$dist" "$path" "$resolve_host" "$max_time"
}

cmd_verify_cf() {
    CURRENT_CMD="verify-cf"
    local host="" path="/" connect_host="" max_time="8"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --host) host="${2:-}"; shift 2 ;;
            --path) path="${2:-}"; shift 2 ;;
            --connect-host|--resolve-host) connect_host="${2:-}"; shift 2 ;;
            --max-time) max_time="${2:-}"; shift 2 ;;
            *) json_err "$CURRENT_CMD" "ERR_BAD_ARG" "Unknown argument: $1" "$EXIT_USAGE" ;;
        esac
    done
    [[ -n "$host" ]] || json_err "$CURRENT_CMD" "ERR_MISSING_ARG" "--host is required" "$EXIT_USAGE"
    require_deps
    verify_http_endpoint "cloudflare" "$host" "$path" "$connect_host" "$max_time"
}

usage() {
    cat <<'EOF'
Usage: cf_fronting.sh <subcommand> [options]

Subcommands:
  zone-info          --zone <root_domain>
  dns-upsert         --zone <root_domain> --name <fqdn> --type <A|AAAA|CNAME> --content <value> [--proxied true|false] [--ttl 1] [--dry-run]
  origin-rule-upsert --zone <root_domain> --host <edge_fqdn> --origin-port <port> [--path-prefix <prefix>] [--description <text>] [--dry-run]
  verify-cloudfront  --dist <xxx.cloudfront.net> --path <effective_path> [--resolve-host <ip_or_host>] [--max-time 8]
  verify-cf          --host <edge_fqdn> --path <effective_path> [--connect-host <ip_or_host>] [--max-time 8]
  --version

Environment:
  CF_Token (or CLOUDFLARE_API_TOKEN)   Cloudflare API Token (never passed as CLI flag)
EOF
}

main() {
    local sub="${1:-}"
    if [[ -z "$sub" || "$sub" == "-h" || "$sub" == "--help" ]]; then
        usage
        exit 0
    fi
    if [[ "$sub" == "--version" ]]; then
        jq -n --arg version "$SCRIPT_VERSION" '{ok: true, version: $version}'
        exit 0
    fi
    shift
    case "$sub" in
        zone-info) cmd_zone_info "$@" ;;
        dns-upsert) cmd_dns_upsert "$@" ;;
        origin-rule-upsert) cmd_origin_rule_upsert "$@" ;;
        verify-cloudfront) cmd_verify_cloudfront "$@" ;;
        verify-cf) cmd_verify_cf "$@" ;;
        *) CURRENT_CMD="$sub"; json_err "$sub" "ERR_UNKNOWN_CMD" "Unknown subcommand: $sub" "$EXIT_USAGE" ;;
    esac
}

main "$@"
