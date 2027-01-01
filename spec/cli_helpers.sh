#!/usr/bin/env bash
set -euo pipefail

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cli="${repo_dir}/cli.sh"

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_eq() {
    [[ "$1" == "$2" ]] || fail "expected [$2], got [$1]${3:+ ($3)}"
}

run_cli() {
    V2RAY_AGENT_ROOT="${mock_root}" \
    V2RAY_AGENT_ACME_DIR="${mock_acme}" \
    V2RAY_AGENT_NGINX_CONF_DIR="${mock_nginx}" \
    bash "${cli}" "$@"
}

tmp_dir=$(mktemp -d)
trap 'rm -rf "${tmp_dir}"' EXIT

mock_root="${tmp_dir}/v2ray-agent"
mock_acme="${tmp_dir}/acme"
mock_nginx="${tmp_dir}/nginx"
mkdir -p "${mock_root}" "${mock_acme}" "${mock_nginx}"

# 1. Version & preflight (offline)
out=$(run_cli --version)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "version ok"

out=$(run_cli preflight --skip-ip-check --skip-port-check)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "preflight ok"
assert_eq "$(jq -r '.data.ready' <<<"${out}")" "true" "preflight ready"
assert_eq "$(jq -r '.data.dependencies.jq' <<<"${out}")" "true" "preflight jq"

# 2. Empty status
out=$(run_cli status)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "empty status ok"
assert_eq "$(jq -r '.data.installed' <<<"${out}")" "false" "empty status installed"
assert_eq "$(jq -r '.data.main_core' <<<"${out}")" "none" "empty status main_core"
assert_eq "$(jq -r '.data.subscribe.type' <<<"${out}")" "null" "empty status subscribe.type null"

# 3. Populate a mock coexistence environment:
#    sing-box (TUIC + Reality+Vision) + standalone Xray (XHTTP+TLS)
mkdir -p "${mock_root}/xray/conf" \
         "${mock_root}/sing-box/conf/config" \
         "${mock_root}/tls" \
         "${mock_root}/subscribe_local/default" \
         "${mock_root}/subscribe_local/clashMeta" \
         "${mock_root}/subscribe_local/sing-box"

cat >"${mock_root}/xray/conf/14_VLESS_XHTTP_TLS_inbounds.json" <<'EOF'
{
  "inbounds": [
    {
      "port": 11451,
      "protocol": "vless",
      "settings": {
        "clients": [
          {"id": "11111111-2222-4333-8444-555555555555", "email": "alice-VLESS_XHTTP_TLS"}
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "tlsSettings": {
          "serverName": "origin.example.com",
          "alpn": ["h2"]
        },
        "xhttpSettings": {
          "path": "/demoxHTTP",
          "host": "origin.example.com"
        }
      }
    }
  ]
}
EOF

cat >"${mock_root}/xhttp_tls.json" <<'EOF'
{
  "entry_mode": "direct",
  "listen_port": 11451,
  "advertise_address": "nat.example.com",
  "advertise_port": 21451,
  "alpn": "h2",
  "endpoints": []
}
EOF

cat >"${mock_root}/sing-box/conf/config/07_VLESS_vision_reality_inbounds.json" <<'EOF'
{
  "inbounds": [
    {
      "type": "vless",
      "listen_port": 2443,
      "users": [
        {"name": "alice-singbox_reality_vision", "uuid": "11111111-2222-4333-8444-555555555555", "flow": "xtls-rprx-vision"}
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.microsoft.com",
        "reality": {
          "enabled": true,
          "handshake": {"server": "www.microsoft.com", "server_port": 443},
          "private_key": "PRIVATE_KEY_MOCK"
        }
      }
    }
  ]
}
EOF
printf 'publicKey:ABCDEF1234567890XYZ\n' >"${mock_root}/sing-box/conf/config/reality_key"

cat >"${mock_root}/sing-box/conf/config/09_tuic_inbounds.json" <<'EOF'
{
  "inbounds": [
    {
      "type": "tuic",
      "listen_port": 3443,
      "congestion_control": "bbr",
      "users": [
        {"name": "alice-singbox_tuic", "uuid": "11111111-2222-4333-8444-555555555555", "password": "11111111-2222-4333-8444-555555555555"}
      ],
      "tls": {
        "enabled": true,
        "server_name": "origin.example.com"
      }
    }
  ]
}
EOF

# Generate a self-signed test cert valid for 60 days
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${mock_root}/tls/origin.example.com.key" \
    -out "${mock_root}/tls/origin.example.com.crt" \
    -days 60 -subj "/CN=origin.example.com" >/dev/null 2>&1

# 4. Status on coexistence environment
out=$(run_cli status)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "coexistence status ok"
assert_eq "$(jq -r '.data.installed' <<<"${out}")" "true" "coexistence installed"
assert_eq "$(jq -r '.data.main_core' <<<"${out}")" "sing-box" "coexistence main_core"
assert_eq "$(jq -r '.data.coexistence' <<<"${out}")" "true" "coexistence flag"
assert_eq "$(jq -r '.data.protocols.xhttp_tls.enabled' <<<"${out}")" "true" "xhttp enabled"
assert_eq "$(jq -r '.data.protocols.xhttp_tls.effective_path' <<<"${out}")" "/demoxHTTP" "xhttp effective_path"
assert_eq "$(jq -r '.data.protocols.xhttp_tls.advertise_port' <<<"${out}")" "21451" "xhttp NAT advertise_port"
assert_eq "$(jq -r '.data.protocols.reality_vision.enabled' <<<"${out}")" "true" "reality_vision enabled"
assert_eq "$(jq -r '.data.protocols.reality_vision.public_key' <<<"${out}")" "ABCD...0XYZ" "reality_vision pubkey redacted"
assert_eq "$(jq -r '.data.protocols.tuic.enabled' <<<"${out}")" "true" "tuic enabled"
assert_eq "$(jq -r '.data.protocols.tuic.listen_port' <<<"${out}")" "3443" "tuic port"
assert_eq "$(jq -r '.data.cert.status' <<<"${out}")" "valid" "cert valid"
assert_eq "$(jq -r '.data.users_count' <<<"${out}")" "1" "users_count"

out=$(run_cli status --show-secrets)
assert_eq "$(jq -r '.data.protocols.reality_vision.public_key' <<<"${out}")" "ABCDEF1234567890XYZ" "reality_vision pubkey unredacted"

# 5. XHTTP endpoint CRUD + dry-run + idempotency
out=$(run_cli xhttp list)
assert_eq "$(jq -r '.data.effective_path' <<<"${out}")" "/demoxHTTP" "xhttp list effective_path"
assert_eq "$(jq -r '.data.endpoints | length' <<<"${out}")" "0" "xhttp list initially empty"

# Dry-run should not mutate file
out=$(run_cli xhttp add --dry-run --name cf-jp --address 1.2.3.4 --mode stream-up --alpn h2 --dl-address d123.cloudfront.net)
assert_eq "$(jq -r '.data.dry_run' <<<"${out}")" "true" "xhttp add dry_run"
assert_eq "$(jq '.endpoints | length' "${mock_root}/xhttp_tls.json")" "0" "dry_run did not write"

# Real add with split download
out=$(run_cli xhttp add --name cf-jp --address 1.2.3.4 --port 443 --mode stream-up --alpn h2 --dl-address d123.cloudfront.net --dl-port 443)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "xhttp add ok"
assert_eq "$(jq -r '.data.action' <<<"${out}")" "added" "xhttp add action"
assert_eq "$(jq -r '.data.endpoint.xmux.hKeepAlivePeriod' <<<"${out}")" "30" "xhttp add default xmux"
assert_eq "$(jq -r '.data.endpoint.download_settings.xhttpSettings.path' <<<"${out}")" "/demoxHTTP" "xhttp add auto dl path"
assert_eq "$(jq -r '.data.endpoint.download_settings.xhttpSettings.extra.xmux.maxConnections' <<<"${out}")" "1" "xhttp add dl xmux"

# Duplicate add without --replace must fail with exit 2
rc=0
dup_out=$(run_cli xhttp add --name cf-jp --address 5.6.7.8) || rc=$?
assert_eq "${rc}" "2" "duplicate xhttp add exit code"
assert_eq "$(jq -r '.error.code' <<<"${dup_out}")" "ERR_ALREADY_EXISTS" "duplicate error code"

# Replace idempotently
out=$(run_cli xhttp add --name cf-jp --address 5.6.7.8 --replace)
assert_eq "$(jq -r '.data.action' <<<"${out}")" "replaced" "xhttp replace action"
assert_eq "$(jq -r '.data.total_endpoints' <<<"${out}")" "1" "xhttp replace keeps count 1"

# Delete by name
out=$(run_cli xhttp delete --name cf-jp)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "xhttp delete ok"
assert_eq "$(jq -r '.data.remaining_endpoints' <<<"${out}")" "0" "xhttp delete remaining 0"

# 6. User list & dry-run add/delete
out=$(run_cli user list)
assert_eq "$(jq -r '.data.count' <<<"${out}")" "1" "user list count"
assert_eq "$(jq -r '.data.users[0].key' <<<"${out}")" "alice" "user list key"
assert_eq "$(jq -r '.data.users[0].uuid' <<<"${out}")" "1111...5555" "user list uuid redacted"

out=$(run_cli user add --dry-run --name bob --uuid 22222222-3333-4444-8555-666666666666)
assert_eq "$(jq -r '.data.dry_run' <<<"${out}")" "true" "user add dry_run"
assert_eq "$(jq -r '.data.inbound_files_count' <<<"${out}")" "3" "user add sees all 3 inbound files across coexistence"

rc=0
bad_user=$(run_cli user add --name "bad-name/1") || rc=$?
assert_eq "${rc}" "2" "invalid username exit code"

out=$(run_cli user delete --dry-run --name alice)
assert_eq "$(jq -r '.data.dry_run' <<<"${out}")" "true" "user delete dry_run"

# 7. Sub export (redacted vs --show-secrets + protocol filtering)
cat >"${mock_root}/subscribe_local/default/alice" <<'EOF'
vless://11111111-2222-4333-8444-555555555555@nat.example.com:21451?encryption=none&security=tls&type=xhttp&path=%2FdemoxHTTP#alice-xhttp
vless://11111111-2222-4333-8444-555555555555@1.2.3.4:2443?encryption=none&security=reality&flow=xtls-rprx-vision#alice-reality
tuic://11111111-2222-4333-8444-555555555555:11111111-2222-4333-8444-555555555555@origin.example.com:3443?congestion_control=bbr#alice-tuic
EOF
printf '  - name: alice-xhttp\n    type: vless\n' >"${mock_root}/subscribe_local/clashMeta/alice"
printf '[{"tag":"alice-tuic","type":"tuic"}]\n' >"${mock_root}/subscribe_local/sing-box/alice"

out=$(run_cli sub export --user alice --format all)
assert_eq "$(jq -r '.data.secrets_redacted' <<<"${out}")" "true" "sub export redacted default"
assert_eq "$(jq -r '.data.users[0].uri_count' <<<"${out}")" "3" "sub export all 3 uris"
assert_eq "$(jq -r '.data.users[0].uris[0].uri' <<<"${out}")" "[REDACTED: pass --show-secrets to reveal]" "uri redacted"

out=$(run_cli sub export --user alice --protocol xhttp_tls --show-secrets)
assert_eq "$(jq -r '.data.users[0].uri_count' <<<"${out}")" "1" "sub export filter xhttp_tls"
assert_eq "$(jq -r '.data.users[0].uris[0].tag' <<<"${out}")" "alice-xhttp" "sub export xhttp tag"

out=$(run_cli sub export --user alice --protocol tuic --show-secrets)
assert_eq "$(jq -r '.data.users[0].uri_count' <<<"${out}")" "1" "sub export filter tuic"
assert_eq "$(jq -r '.data.users[0].uris[0].scheme' <<<"${out}")" "tuic" "sub export tuic scheme"

out=$(run_cli sub export --user alice --protocol reality_vision --show-secrets)
assert_eq "$(jq -r '.data.users[0].uri_count' <<<"${out}")" "1" "sub export filter reality_vision"
assert_eq "$(jq -r '.data.users[0].uris[0].tag' <<<"${out}")" "alice-reality" "sub export reality tag"

# 8. Cert status & renew guard
out=$(run_cli cert status)
assert_eq "$(jq -r '.data.status' <<<"${out}")" "valid" "cert status valid"
assert_eq "$(jq -r '.data.source' <<<"${out}")" "custom" "cert source custom"

rc=0
renew_custom=$(run_cli cert renew) || rc=$?
assert_eq "${rc}" "3" "custom cert renew rejected with exit 3"
assert_eq "$(jq -r '.error.code' <<<"${renew_custom}")" "ERR_CUSTOM_CERT" "custom cert error code"

# Simulate acme-managed valid cert -> renew should skip cleanly
mkdir -p "${mock_acme}/origin.example.com_ecc"
cp "${mock_root}/tls/origin.example.com.crt" "${mock_acme}/origin.example.com_ecc/origin.example.com.cer"
cp "${mock_root}/tls/origin.example.com.key" "${mock_acme}/origin.example.com_ecc/origin.example.com.key"
out=$(run_cli cert renew)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "acme valid cert renew ok"
assert_eq "$(jq -r '.data.renewed' <<<"${out}")" "false" "acme valid cert skipped"
assert_eq "$(jq -r '.data.reason' <<<"${out}")" "still_valid" "acme valid cert reason"

# 9. Service restart dry-run & logs
printf 'line1\nline2\nline3\n' >"${mock_root}/xray/error.log"
out=$(run_cli service restart --core xray --dry-run)
assert_eq "$(jq -r '.data.results[0].action' <<<"${out}")" "would_restart" "service restart dry_run"

out=$(run_cli service logs --core xray --lines 2)
assert_eq "$(jq -r '.data.count' <<<"${out}")" "2" "service logs count"
assert_eq "$(jq -r '.data.lines[1]' <<<"${out}")" "line3" "service logs tail"

# 10. cert issue guards & dry-run
out=$(run_cli cert issue --domain origin.example.com --dns cf)
assert_eq "$(jq -r '.data.issued' <<<"${out}")" "false" "cert issue skips already valid"
assert_eq "$(jq -r '.data.reason' <<<"${out}")" "already_valid" "cert issue already_valid reason"

rc=0
missing_cf=$(CF_Token="" run_cli cert issue --domain new.example.com --dns cf) || rc=$?
assert_eq "${rc}" "3" "cert issue missing CF_Token exit 3"
assert_eq "$(jq -r '.error.code' <<<"${missing_cf}")" "ERR_MISSING_CREDENTIAL" "cert issue missing CF_Token code"

out=$(CF_Token="dummy-token" run_cli cert issue --domain new.example.com --dns cf --dry-run)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "cert issue dry-run ok"
assert_eq "$(jq -r '.data.keylength' <<<"${out}")" "ec-384" "cert issue ec-384"

# 11. install dry-run (coexistence vs single-core)
out=$(run_cli install --dry-run --protocols xhttp_tls,reality_vision,tuic --domain hkg2.1080999.xyz --xhttp-port 11451 --xhttp-path demo --reality-port 11452 --tuic-port 11465)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "install coexistence dry-run ok"
assert_eq "$(jq -r '.data.plan.main_core' <<<"${out}")" "sing-box" "install coexistence main_core"
assert_eq "$(jq -r '.data.plan.coexistence' <<<"${out}")" "true" "install coexistence flag"
assert_eq "$(jq -r '.data.plan.protocols.xhttp_tls.effective_path' <<<"${out}")" "/demoxHTTP" "install effective_path"
assert_eq "$(jq -r '.data.plan.protocols.tuic.listen_port' <<<"${out}")" "11465" "install tuic port"

out=$(run_cli install --dry-run --protocols xhttp_tls,reality_vision --domain hkg2.1080999.xyz)
assert_eq "$(jq -r '.data.plan.main_core' <<<"${out}")" "xray" "install xray-only main_core"
assert_eq "$(jq -r '.data.plan.coexistence' <<<"${out}")" "false" "install xray-only coexistence false"

# 12. install --reality-self-fallback dry-run
out=$(run_cli install --dry-run --protocols reality_vision --domain hkg2.1080999.xyz --reality-port 11452 --reality-self-fallback --reality-fallback-port 31310)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "install self-fallback dry-run ok"
assert_eq "$(jq -r '.data.plan.protocols.reality_vision.sni' <<<"${out}")" "hkg2.1080999.xyz" "self-fallback sni"
assert_eq "$(jq -r '.data.plan.protocols.reality_vision.target' <<<"${out}")" "127.0.0.1:31310" "self-fallback target"
assert_eq "$(jq -r '.data.plan.protocols.reality_vision.self_fallback' <<<"${out}")" "true" "self-fallback flag"

rc=0
missing_dom=$(run_cli install --dry-run --protocols reality_vision --reality-self-fallback) || rc=$?
assert_eq "${rc}" "2" "self-fallback without --domain exit 2"

# 13. sub enable / disable dry-run
out=$(run_cli sub enable --dry-run --domain origin.example.com --port 11455)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "sub enable dry-run ok"
assert_eq "$(jq -r '.data.port' <<<"${out}")" "11455" "sub enable port"

out=$(run_cli sub disable)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "sub disable already_disabled ok"
assert_eq "$(jq -r '.data.already_disabled' <<<"${out}")" "true" "sub disable already_disabled flag"

# 14. self-install symlink
mock_bin="${tmp_dir}/bin/vasma-cli"
out=$(run_cli self-install --dry-run --bin "${mock_bin}")
assert_eq "$(jq -r '.data.dry_run' <<<"${out}")" "true" "self-install dry-run"
out=$(run_cli self-install --bin "${mock_bin}")
assert_eq "$(jq -r '.data.installed' <<<"${out}")" "true" "self-install installed"
assert_eq "$(jq -r '.data.vasma_installed' <<<"${out}")" "true" "self-install vasma installed"
[[ -L "${mock_bin}" ]] || fail "vasma-cli symlink not created"
[[ -L "${tmp_dir}/bin/vasma" ]] || fail "vasma symlink not created"
out=$(V2RAY_AGENT_ROOT="${mock_root}" V2RAY_AGENT_ACME_DIR="${mock_acme}" V2RAY_AGENT_NGINX_CONF_DIR="${mock_nginx}" "${mock_bin}" status)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "running via vasma-cli symlink ok"

# 15. anytls, vless_ws, hysteria2 install dry-run, status, and sub export filters
out=$(run_cli install --dry-run --protocols anytls,vless_ws,hysteria2 --domain origin.example.com --anytls-port 11453 --ws-port 11454 --ws-path cdn --hy2-port 11466 --hy2-up 200 --hy2-down 500)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "install extra protocols dry-run ok"
assert_eq "$(jq -r '.data.plan.main_core' <<<"${out}")" "sing-box" "extra protocols main_core"
assert_eq "$(jq -r '.data.plan.protocols.anytls.listen_port' <<<"${out}")" "11453" "anytls port"
assert_eq "$(jq -r '.data.plan.protocols.vless_ws.effective_path' <<<"${out}")" "/cdnws" "vless_ws effective_path"
assert_eq "$(jq -r '.data.plan.protocols.hysteria2.listen_port' <<<"${out}")" "11466" "hysteria2 port"

# Exact leading-slash paths should be preserved verbatim without forced suffixes
out=$(run_cli install --dry-run --protocols xhttp_tls,vless_ws --domain origin.example.com --xhttp-path /api/v1/stream --ws-path /ws/stream)
assert_eq "$(jq -r '.data.plan.protocols.xhttp_tls.effective_path' <<<"${out}")" "/api/v1/stream" "exact xhttp path preserved"
assert_eq "$(jq -r '.data.plan.protocols.vless_ws.effective_path' <<<"${out}")" "/ws/stream" "exact ws path preserved"

cat >"${mock_root}/sing-box/conf/config/13_anytls_inbounds.json" <<'EOF'
{"inbounds":[{"type":"anytls","listen_port":11453,"tls":{"server_name":"origin.example.com"}}]}
EOF
cat >"${mock_root}/sing-box/conf/config/03_VLESS_WS_inbounds.json" <<'EOF'
{"inbounds":[{"type":"vless","listen_port":11454,"tls":{"server_name":"origin.example.com"},"transport":{"type":"ws","path":"/cdnws"}}]}
EOF
cat >"${mock_root}/sing-box/conf/config/06_hysteria2_inbounds.json" <<'EOF'
{"inbounds":[{"type":"hysteria2","listen_port":11466,"up_mbps":500,"down_mbps":200,"tls":{"server_name":"origin.example.com"}}]}
EOF

out=$(run_cli status)
assert_eq "$(jq -r '.data.protocols.anytls.enabled' <<<"${out}")" "true" "status anytls enabled"
assert_eq "$(jq -r '.data.protocols.vless_ws.effective_path' <<<"${out}")" "/cdnws" "status vless_ws path"
assert_eq "$(jq -r '.data.protocols.hysteria2.listen_port' <<<"${out}")" "11466" "status hy2 port"

cat >>"${mock_root}/subscribe_local/default/alice" <<'EOF'
anytls://11111111-2222-4333-8444-555555555555@origin.example.com:11453/?sni=origin.example.com#alice-anytls
vless://11111111-2222-4333-8444-555555555555@origin.example.com:11454?encryption=none&security=tls&type=ws&path=%2Fcdnws#alice-ws
hysteria2://11111111-2222-4333-8444-555555555555@origin.example.com:11466?sni=origin.example.com#alice-hy2
EOF

assert_eq "$(run_cli sub export --user alice --protocol anytls | jq -r '.data.users[0].uri_count')" "1" "sub export filter anytls"
assert_eq "$(run_cli sub export --user alice --protocol vless_ws | jq -r '.data.users[0].uri_count')" "1" "sub export filter vless_ws"
assert_eq "$(run_cli sub export --user alice --protocol hysteria2 | jq -r '.data.users[0].uri_count')" "1" "sub export filter hysteria2"

# 16. sub urls (read-only redacted vs --show-secrets)
rc=0
run_cli sub urls >/dev/null || rc=$?
assert_eq "${rc}" "4" "sub urls when disabled exit 4"

printf 'testsalt123\n' >"${mock_root}/subscribe_local/subscribeSalt"
cat >"${mock_nginx}/subscribe.conf" <<'EOF'
server {
    listen 11455 ssl;
    server_name origin.example.com;
    location ~ ^/s/(clashMeta|default|clashMetaProfiles|sing-box|sing-box_profiles)/(.*) {
        alias /etc/v2ray-agent/subscribe/$1/$2;
    }
}
EOF
out=$(run_cli sub urls --user alice)
assert_eq "$(jq -r '.ok' <<<"${out}")" "true" "sub urls redacted ok"
assert_eq "$(jq -r '.data.secrets_redacted' <<<"${out}")" "true" "sub urls redacted flag"
assert_eq "$(jq -r '.data.subscriptions[0].default' <<<"${out}")" "[REDACTED: pass --show-secrets to reveal]" "sub urls default redacted"

out=$(run_cli sub urls --user alice --show-secrets)
assert_eq "$(jq -r '.data.secrets_redacted' <<<"${out}")" "false" "sub urls unredacted flag"
expected_md5=$(printf '%s\n' "alicetestsalt123" | md5sum | awk '{print $1}')
assert_eq "$(jq -r '.data.subscriptions[0].default' <<<"${out}")" "https://origin.example.com:11455/s/default/${expected_md5}" "sub urls default md5 matches install.sh"
assert_eq "$(jq -r '.data.subscriptions[0].clash' <<<"${out}")" "https://origin.example.com:11455/s/clashMetaProfiles/${expected_md5}" "sub urls clash profile path matches install.sh"

printf 'cli helper tests passed\n'
