#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/skills/cdn-proxy-fronting/scripts/cf_fronting.sh"
TEMPLATE="${REPO_ROOT}/skills/cdn-proxy-fronting/resources/cloudfront-distribution-template.json"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local got="$1" expected="$2" label="$3"
    if [[ "$got" != "$expected" ]]; then
        fail "${label}: expected '${expected}', got '${got}'"
    fi
}

# 1. Template renders to valid JSON when placeholders are substituted
rendered="$(sed \
    -e 's/__CALLER_REFERENCE__/test-ref-1/g' \
    -e 's/__COMMENT__/test comment/g' \
    -e 's/__PRICE_CLASS__/PriceClass_All/g' \
    -e 's/__ORIGIN_DOMAIN__/origin.example.com/g' \
    -e 's/__ORIGIN_PORT__/11451/g' \
    "$TEMPLATE")"
assert_eq "$(printf '%s' "$rendered" | jq -r '.Origins.Items[0].CustomOriginConfig.HTTPSPort')" "11451" "template origin port"
assert_eq "$(printf '%s' "$rendered" | jq -r '.DefaultCacheBehavior.CachePolicyId')" "4135ea2d-6df8-44a3-9df3-4b5a84be39ad" "template cache policy"
assert_eq "$(printf '%s' "$rendered" | jq -r '.DefaultCacheBehavior.OriginRequestPolicyId')" "b689b0a8-53d0-40ab-baf2-68738e2966ac" "template origin request policy"

# 2. Mock curl environment for offline API & verify tests
TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

cat > "${TMPDIR_TEST}/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
method="GET"
url=""
data=""
args=("$@")
i=0
while (( i < ${#args[@]} )); do
    case "${args[$i]}" in
        -X) method="${args[$((i+1))]}"; i=$((i+2)) ;;
        --data) data="${args[$((i+1))]}"; i=$((i+2)) ;;
        -H|--max-time|--connect-to|-D|-o) i=$((i+2)) ;;
        -sS|--http2) i=$((i+1)) ;;
        http://*|https://*) url="${args[$i]}"; i=$((i+1)) ;;
        *) i=$((i+1)) ;;
    esac
done

case "$url" in
    *"/zones?name=example.com")
        echo '{"success":true,"result":[{"id":"zone_123","name":"example.com"}]}'
        ;;
    *"/zones/zone_123/settings/ssl")
        echo '{"success":true,"result":{"value":"strict"}}'
        ;;
    *"/zones/zone_123/settings/http2")
        echo '{"success":true,"result":{"value":"on"}}'
        ;;
    *"/zones/zone_123/settings/websockets")
        echo '{"success":true,"result":{"value":"on"}}'
        ;;
    *"/zones/zone_123/dns_records?type=A&name=new.example.com")
        echo '{"success":true,"result":[]}'
        ;;
    *"/zones/zone_123/dns_records?type=CNAME&name=edge.example.com")
        echo '{"success":true,"result":[{"id":"rec_999","type":"CNAME","name":"edge.example.com","content":"old.example.com","proxied":true,"ttl":1}]}'
        ;;
    *"/zones/zone_123/dns_records")
        if [[ "$method" == "POST" ]]; then
            printf '%s' "$data" | jq '{success: true, result: (. + {id: "rec_new_1"})}'
        fi
        ;;
    *"/zones/zone_123/dns_records/rec_999")
        if [[ "$method" == "PUT" ]]; then
            printf '%s' "$data" | jq '{success: true, result: (. + {id: "rec_999"})}'
        fi
        ;;
    *"/zones/zone_123/rulesets/phases/http_request_origin/entrypoint")
        if [[ "$method" == "GET" ]]; then
            cat <<'JSON'
{"success":true,"result":{"id":"rs_1","description":"Origin rules","rules":[{"id":"r1","version":"1","last_updated":"2026-01-01","action":"route","description":"Keep existing","enabled":true,"expression":"(http.host eq \"keep.example.com\")","action_parameters":{"origin":{"port":8443}}}]}}
JSON
        elif [[ "$method" == "PUT" ]]; then
            printf '%s' "$data" | jq '{success: true, result: {id: "rs_1", rules: .rules}}'
        fi
        ;;
    "https://d123.cloudfront.net/api/v1/stream")
        printf 'HTTP/2 404 \r\nx-cache: Error from cloudfront\r\nx-amz-cf-pop: NRT20-P2\r\n\r\n'
        ;;
    "https://edge.example.com/api/v1/stream")
        printf 'HTTP/2 404 \r\ncf-ray: 9123456789abcdef-HKG\r\nserver: cloudflare\r\n\r\n'
        ;;
    *)
        echo '{"success":false,"errors":[{"code":9999,"message":"unmocked url: '"$url"'"}]}'
        ;;
esac
MOCK
chmod +x "${TMPDIR_TEST}/curl"

export PATH="${TMPDIR_TEST}:${PATH}"
export CF_Token="test-dummy-token"

# 3. zone-info
out="$("$SCRIPT" zone-info --zone example.com)"
assert_eq "$(printf '%s' "$out" | jq -r '.ok')" "true" "zone-info ok"
assert_eq "$(printf '%s' "$out" | jq -r '.data.settings.ssl')" "strict" "zone-info ssl"

# 4. dns-upsert dry-run create
out="$("$SCRIPT" dns-upsert --dry-run --zone example.com --name new.example.com --type A --content 1.2.3.4 --proxied false)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.action')" "would_create" "dns dry-run create"
assert_eq "$(printf '%s' "$out" | jq -r '.data.record.proxied')" "false" "dns dry-run proxied"

# 5. dns-upsert apply update
out="$("$SCRIPT" dns-upsert --zone example.com --name edge.example.com --type CNAME --content origin.example.com --proxied true)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.action')" "updated" "dns update action"
assert_eq "$(printf '%s' "$out" | jq -r '.data.record.id')" "rec_999" "dns update id"

# 6. origin-rule-upsert preserves existing rules & adds new rule
out="$("$SCRIPT" origin-rule-upsert --dry-run --zone example.com --host edge.example.com --origin-port 11451)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.action')" "would_create" "origin-rule dry-run action"
assert_eq "$(printf '%s' "$out" | jq -r '.data.total_rules')" "2" "origin-rule preserves existing rule"

out="$("$SCRIPT" origin-rule-upsert --zone example.com --host edge.example.com --origin-port 11451)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.action')" "created" "origin-rule apply action"
assert_eq "$(printf '%s' "$out" | jq -r '.data.total_rules')" "2" "origin-rule apply total rules"

# 7. origin-rule-upsert idempotent update on existing host
out="$("$SCRIPT" origin-rule-upsert --zone example.com --host keep.example.com --origin-port 11452)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.action')" "updated" "origin-rule idempotent update"
assert_eq "$(printf '%s' "$out" | jq -r '.data.total_rules')" "1" "origin-rule update keeps count"

# 7b. origin-rule-upsert with --path-prefix (host + URI path prefix routing)
out="$("$SCRIPT" origin-rule-upsert --dry-run --zone example.com --host keep.example.com --path-prefix /api/v1/stream --origin-port 11451)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.action')" "would_create" "origin-rule path-prefix action"
assert_eq "$(printf '%s' "$out" | jq -r '.data.total_rules')" "2" "origin-rule path-prefix preserves host rule"
assert_eq "$(printf '%s' "$out" | jq -r '.data.rule.expression')" '(http.host eq "keep.example.com" and starts_with(http.request.uri.path, "/api/v1/stream"))' "origin-rule path-prefix expression"

# 8. verify-cloudfront & verify-cf header parsing
out="$("$SCRIPT" verify-cloudfront --dist d123.cloudfront.net --path /api/v1/stream --resolve-host 1.1.1.1)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.http_status')" "404" "verify-cloudfront http_status"
assert_eq "$(printf '%s' "$out" | jq -r '.data.x_amz_cf_pop')" "NRT20-P2" "verify-cloudfront pop"

out="$("$SCRIPT" verify-cf --host edge.example.com --path /api/v1/stream)"
assert_eq "$(printf '%s' "$out" | jq -r '.data.http_status')" "404" "verify-cf http_status"
assert_eq "$(printf '%s' "$out" | jq -r '.data.cf_ray')" "9123456789abcdef-HKG" "verify-cf ray"

# 9. Missing token fails with exit code 2 and never leaks secrets
set +e
unset CF_Token CLOUDFLARE_API_TOKEN
err_out="$("$SCRIPT" zone-info --zone example.com)"
rc=$?
set -e
assert_eq "$rc" "2" "missing token exit code"
assert_eq "$(printf '%s' "$err_out" | jq -r '.error.code')" "ERR_NO_TOKEN" "missing token error code"

echo "cf_fronting helper tests passed"
