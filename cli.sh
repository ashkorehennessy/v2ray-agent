#!/usr/bin/env bash
set -euo pipefail

# AI-operable non-interactive CLI wrapper for v2ray-agent (vasma-cli).
# Sources install.sh in library mode (V2RAY_AGENT_LIB_ONLY=true) to reuse
# battle-tested helpers while keeping upstream merge conflicts minimal.
#
# Output contract:
#   - stdout: single valid JSON object {"ok":true/false, "command":"...", ...}
#   - stderr: human/diagnostic logs (ANSI stripped)
# Exit codes:
#   0 = success
#   2 = invalid arguments / usage
#   3 = preflight check failed / permission error
#   4 = not installed / resource not found
#   5 = runtime / validation / rollback error

CLI_VERSION="0.3.0"
SCRIPT_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
    SCRIPT_PATH=$(readlink -f "${SCRIPT_PATH}" 2>/dev/null || printf '%s' "${SCRIPT_PATH}")
fi
SCRIPT_DIR=$(cd "$(dirname "${SCRIPT_PATH}")" && pwd)
V2RAY_AGENT_INSTALL_SCRIPT="${V2RAY_AGENT_INSTALL_SCRIPT:-${SCRIPT_DIR}/install.sh}"
V2RAY_AGENT_ROOT="${V2RAY_AGENT_ROOT:-/etc/v2ray-agent}"
V2RAY_AGENT_ACME_DIR="${V2RAY_AGENT_ACME_DIR:-${HOME}/.acme.sh}"
V2RAY_AGENT_NGINX_CONF_DIR_EXPLICIT="${V2RAY_AGENT_NGINX_CONF_DIR:-}"
if [[ -n "${V2RAY_AGENT_NGINX_CONF_DIR_EXPLICIT}" ]]; then
    V2RAY_AGENT_NGINX_CONF_DIR="${V2RAY_AGENT_NGINX_CONF_DIR_EXPLICIT}"
elif [[ -d /etc/nginx/http.d ]]; then
    V2RAY_AGENT_NGINX_CONF_DIR="/etc/nginx/http.d"
else
    V2RAY_AGENT_NGINX_CONF_DIR="/etc/nginx/conf.d"
fi

DRY_RUN=false
SHOW_SECRETS=false
CURRENT_CMD="cli"

# Exit code constants
readonly EXIT_OK=0
readonly EXIT_ARGS=2
readonly EXIT_PREFLIGHT=3
readonly EXIT_NOT_FOUND=4
readonly EXIT_RUNTIME=5

strip_ansi() {
    sed -E 's/\x1B\[[0-9;]*[[:alpha:]]//g'
}

log_err() {
    printf '[vasma-cli] %s\n' "$*" >&2
}

json_ok() {
    local data_json=${1:-"{}"}
    jq -n \
        --arg cmd "${CURRENT_CMD}" \
        --argjson data "${data_json}" \
        '{ok: true, command: $cmd, data: $data}'
}

json_err() {
    local exit_code=$1
    local err_code=$2
    local message=$3
    local details_json=${4:-null}
    jq -n \
        --arg cmd "${CURRENT_CMD}" \
        --arg code "${err_code}" \
        --arg message "${message}" \
        --argjson details "${details_json}" \
        '{ok: false, command: $cmd, error: ({code: $code, message: $message} + (if $details == null then {} else {details: $details} end))}'
    exit "${exit_code}"
}

require_jq() {
    if ! command -v jq >/dev/null 2>&1; then
        printf '{"ok":false,"command":"%s","error":{"code":"ERR_DEPENDENCY","message":"jq is required"}}\n' "${CURRENT_CMD}"
        exit "${EXIT_PREFLIGHT}"
    fi
}

mask_secret() {
    local val=$1
    if [[ "${SHOW_SECRETS}" == true ]]; then
        printf '%s' "${val}"
        return 0
    fi
    if [[ -z "${val}" ]]; then
        printf ''
    elif ((${#val} <= 8)); then
        printf '***'
    else
        printf '%s...%s' "${val:0:4}" "${val: -4}"
    fi
}

load_install_lib() {
    if [[ ! -f "${V2RAY_AGENT_INSTALL_SCRIPT}" ]]; then
        json_err "${EXIT_RUNTIME}" "ERR_MISSING_INSTALL_SH" "Cannot find install.sh at ${V2RAY_AGENT_INSTALL_SCRIPT}"
    fi
    # Source install.sh with library guard so menu/init never run automatically.
    # shellcheck disable=SC1090
    V2RAY_AGENT_LIB_ONLY=true source "${V2RAY_AGENT_INSTALL_SCRIPT}"
    initVar "" >/dev/null 2>&1 || true
    printN=
    nginxConfigPath="${V2RAY_AGENT_NGINX_CONF_DIR%/}/"
    xhttpTLSEndpointConfigFile="${V2RAY_AGENT_ROOT}/xhttp_tls.json"
    # Detect OS release for Alpine vs systemd service handling without failing.
    if [[ -f /etc/alpine-release ]]; then
        release="alpine"
    elif [[ -f /etc/debian_version ]]; then
        release="debian"
    else
        release="linux"
    fi
    set +u +o pipefail
    checkWgetShowProgress >/dev/null 2>&1 || true
    set -u -o pipefail
}

# Run an install.sh function in the CURRENT shell (preserving variable assignments)
# with stdout/stderr captured, ANSI-stripped, and flushed synchronously to stderr.
run_lib_quiet() {
    local rc=0 tmp_out
    tmp_out=$(mktemp "${TMPDIR:-/tmp}/vasma-cli-lib.XXXXXX") || return 1
    set +u +o pipefail
    "$@" >"${tmp_out}" 2>&1 || rc=$?
    set -u -o pipefail
    strip_ansi <"${tmp_out}" >&2 || true
    rm -f "${tmp_out}"
    return "${rc}"
}

usage() {
    cat >&2 <<'EOF'
Usage: cli.sh <command> [subcommand] [options]

Global options:
  --dry-run         Preview mutating actions without modifying files or services
  --show-secrets    Include raw UUIDs, URIs, keys, and subscription URLs (default: redacted)
  -h, --help        Show this help

Commands:
  preflight [--domain <fqdn>] [--ports <p1,p2>] [--skip-port-check] [--skip-ip-check]
  status
  xhttp list
  xhttp add --name <n> --address <host> [--port 443] [--mode packet-up|stream-up|auto]
            [--alpn h2|h3|h2,h3] [--sni <fqdn>] [--host <fqdn>]
            [--dl-address <host> --dl-port 443 --dl-sni <fqdn> --dl-path <path> --dl-alpn h2]
            [--replace] [--publish]
  xhttp delete (--name <n> | --index <i>) [--publish]
  sub export [--user <key>] [--format uri|clash|singbox|all] [--protocol xhttp_tls|reality_vision|tuic|anytls|vless_ws|hysteria2|all]
  sub urls [--user <key>]
  sub publish
  sub enable --domain <fqdn> --port <port> [--salt <salt>]
  sub disable
  user list
  user add --name <email_prefix> [--uuid <uuid>] [--publish]
  user delete (--name <key> | --uuid <uuid>) [--publish]
  cert status [--domain <fqdn>]
  cert issue --domain <fqdn> --dns cf [--ca letsencrypt|zerossl] [--email <email>] [--force]
  cert renew [--domain <fqdn>] [--force]
  install --protocols <xhttp_tls,reality_vision,tuic,anytls,vless_ws,hysteria2> [--domain <fqdn>]
          [--user <name>] [--uuid <uuid>]
          [--xhttp-port 11451] [--xhttp-path <path>] [--xhttp-alpn h2|h3|h2,h3] [--xhttp-mode direct|tunnel]
          [--advertise-address <host>] [--advertise-port <port>]
          [--reality-port 11452] [--reality-sni www.microsoft.com] [--reality-target-port 443]
          [--reality-self-fallback] [--reality-fallback-port 31310]
          [--tuic-port 11465] [--tuic-cc bbr|cubic|new_reno]
          [--anytls-port 11453]
          [--ws-port 11454] [--ws-path <path>]
          [--hy2-port 11466] [--hy2-up 100] [--hy2-down 100]
          [--dns cf] [--skip-cert]
  self-install [--bin /usr/local/bin/vasma-cli]
  service restart|reload [--core xray|singbox|nginx|all]
  service logs [--core xray|singbox|nginx] [--lines 50]
EOF
}

# ==============================================================================
# Core inspection helpers (respect V2RAY_AGENT_ROOT for offline testing)
# ==============================================================================

detect_install_state() {
    local root="${V2RAY_AGENT_ROOT}"
    local xray_bin="${root}/xray/xray"
    local xray_conf="${root}/xray/conf"
    local sb_bin="${root}/sing-box/sing-box"
    local sb_conf_dir="${root}/sing-box/conf/config"
    local sb_merged="${root}/sing-box/conf/config.json"

    CLI_MAIN_CORE="none"
    CLI_COEXISTENCE=false
    CLI_XRAY_CONF_DIR=""
    CLI_SB_CONF_DIR=""
    coreInstallType=""
    configPath=""
    xrayConfigPath=""
    singBoxConfigPath=""
    ctlPath=""

    local has_xray_conf=false
    local has_xray_xhttp_tls=false
    local has_xray_other=false
    local has_sb_conf=false

    if [[ -d "${xray_conf}" ]]; then
        [[ -f "${xray_conf}/14_VLESS_XHTTP_TLS_inbounds.json" ]] && has_xray_xhttp_tls=true
        if [[ -n "$(find "${xray_conf}" -maxdepth 1 -type f -name '*_inbounds.json' ! -name '14_VLESS_XHTTP_TLS_inbounds.json' -print -quit 2>/dev/null)" ]]; then
            has_xray_other=true
        fi
        if [[ "${has_xray_xhttp_tls}" == true || "${has_xray_other}" == true ]]; then
            has_xray_conf=true
            CLI_XRAY_CONF_DIR="${xray_conf}/"
        fi
    fi

    if [[ -d "${sb_conf_dir}" ]] && [[ -n "$(find "${sb_conf_dir}" -maxdepth 1 -type f -name '*_inbounds.json' -print -quit 2>/dev/null)" ]]; then
        has_sb_conf=true
        CLI_SB_CONF_DIR="${sb_conf_dir}/"
    elif [[ -f "${sb_merged}" ]] && jq -e '[.inbounds[]?] | length > 0' "${sb_merged}" >/dev/null 2>&1; then
        has_sb_conf=true
        CLI_SB_CONF_DIR="${sb_conf_dir}/"
    fi

    if [[ "${has_sb_conf}" == true && "${has_xray_xhttp_tls}" == true && "${has_xray_other}" == false ]]; then
        CLI_MAIN_CORE="sing-box"
        CLI_COEXISTENCE=true
        coreInstallType=2
        ctlPath="${sb_bin}"
        configPath="${CLI_SB_CONF_DIR}"
        singBoxConfigPath="${CLI_SB_CONF_DIR}"
        xrayConfigPath="${CLI_XRAY_CONF_DIR}"
    elif [[ "${has_xray_conf}" == true ]]; then
        CLI_MAIN_CORE="xray"
        coreInstallType=1
        ctlPath="${xray_bin}"
        configPath="${CLI_XRAY_CONF_DIR}"
        xrayConfigPath="${CLI_XRAY_CONF_DIR}"
        if [[ "${has_sb_conf}" == true ]]; then
            CLI_COEXISTENCE=true
            singBoxConfigPath="${CLI_SB_CONF_DIR}"
        fi
    elif [[ "${has_sb_conf}" == true ]]; then
        CLI_MAIN_CORE="sing-box"
        coreInstallType=2
        ctlPath="${sb_bin}"
        configPath="${CLI_SB_CONF_DIR}"
        singBoxConfigPath="${CLI_SB_CONF_DIR}"
    fi
}

get_effective_xhttp_path() {
    local inbound="${V2RAY_AGENT_ROOT}/xray/conf/14_VLESS_XHTTP_TLS_inbounds.json"
    local raw=""
    if [[ -f "${inbound}" ]]; then
        raw=$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path // empty' "${inbound}" 2>/dev/null || true)
    fi
    if [[ -n "${raw}" && "${raw:0:1}" != "/" ]]; then
        raw="/${raw}"
    fi
    printf '%s' "${raw}"
}

get_effective_xhttp_sni() {
    local inbound="${V2RAY_AGENT_ROOT}/xray/conf/14_VLESS_XHTTP_TLS_inbounds.json"
    local ep_file="${V2RAY_AGENT_ROOT}/xhttp_tls.json"
    local sni=""
    if [[ -f "${inbound}" ]]; then
        sni=$(jq -r '.inbounds[0].streamSettings.tlsSettings.serverName // .inbounds[0].streamSettings.xhttpSettings.host // empty' "${inbound}" 2>/dev/null || true)
    fi
    if [[ -z "${sni}" && -f "${ep_file}" ]]; then
        sni=$(jq -r '.advertise_address // empty' "${ep_file}" 2>/dev/null || true)
    fi
    printf '%s' "${sni}"
}

detect_primary_domain() {
    local domain_found=""
    domain_found=$(get_effective_xhttp_sni)
    if [[ -z "${domain_found}" && -f "${V2RAY_AGENT_ROOT}/tls/domain" ]]; then
        domain_found=$(head -n 1 "${V2RAY_AGENT_ROOT}/tls/domain" 2>/dev/null | tr -d '[:space:]')
    fi
    if [[ -z "${domain_found}" && -d "${V2RAY_AGENT_ROOT}/tls" ]]; then
        local first_crt
        first_crt=$(find "${V2RAY_AGENT_ROOT}/tls" -maxdepth 1 -type f -name '*.crt' | sort | head -n 1 || true)
        if [[ -n "${first_crt}" ]]; then
            domain_found=$(basename "${first_crt}" .crt)
        fi
    fi
    if [[ -z "${domain_found}" && -f "${V2RAY_AGENT_NGINX_CONF_DIR%/}/subscribe.conf" ]]; then
        domain_found=$(awk 'BEGIN { RS=";" } { for (i=1; i<NF; i++) if ($i == "server_name") { print $(i+1); exit }}' "${V2RAY_AGENT_NGINX_CONF_DIR%/}/subscribe.conf" 2>/dev/null || true)
    fi
    printf '%s' "${domain_found}"
}

build_cert_status_json() {
    local target_domain=${1:-}
    [[ -z "${target_domain}" ]] && target_domain=$(detect_primary_domain)

    if [[ -z "${target_domain}" ]]; then
        jq -n '{found: false, domain: null, status: "not_found"}'
        return 0
    fi

    local tls_dir="${V2RAY_AGENT_ROOT}/tls"
    local cert_path="${tls_dir}/${target_domain}.crt"
    local key_path="${tls_dir}/${target_domain}.key"
    local acme_dir="${V2RAY_AGENT_ACME_DIR}"
    local source_type="custom"
    local acme_domain="${target_domain}"

    local root_domain
    root_domain=$(printf '%s' "${target_domain}" | awk -F "." '{$1=""; print $0}' | sed 's/^[[:space:]]*//; s/ /./g')

    if [[ -s "${acme_dir}/${target_domain}_ecc/${target_domain}.cer" ]]; then
        source_type="acme"
        [[ ! -s "${cert_path}" ]] && cert_path="${acme_dir}/${target_domain}_ecc/${target_domain}.cer"
        [[ ! -s "${key_path}" ]] && key_path="${acme_dir}/${target_domain}_ecc/${target_domain}.key"
    elif [[ -n "${root_domain}" && -s "${acme_dir}/*.${root_domain}_ecc/*.${root_domain}.cer" ]]; then
        source_type="acme_wildcard"
        acme_domain="*.${root_domain}"
        if [[ ! -s "${cert_path}" ]]; then
            cert_path="${acme_dir}/*.${root_domain}_ecc/*.${root_domain}.cer"
            key_path="${acme_dir}/*.${root_domain}_ecc/*.${root_domain}.key"
        fi
    fi

    if [[ ! -s "${cert_path}" ]]; then
        jq -n --arg domain "${target_domain}" '{found: false, domain: $domain, status: "missing"}'
        return 0
    fi

    local not_after subject issuer expiry_ts now_ts rem_sec rem_days expired needs_renewal status_str
    not_after=$(openssl x509 -in "${cert_path}" -noout -dateopt iso_8601 -enddate 2>/dev/null | sed 's/^notAfter=//' || true)
    if [[ -z "${not_after}" ]]; then
        not_after=$(openssl x509 -in "${cert_path}" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || true)
    fi
    subject=$(openssl x509 -in "${cert_path}" -noout -subject 2>/dev/null | sed 's/^subject=//' || true)
    issuer=$(openssl x509 -in "${cert_path}" -noout -issuer 2>/dev/null | sed 's/^issuer=//' || true)

    local parse_str="${not_after%Z}"
    if [[ -z "${not_after}" ]]; then
        expiry_ts=""
    elif expiry_ts=$(date -u +%s -d "${parse_str}" 2>/dev/null); then
        :
    elif expiry_ts=$(date +%s -d "${not_after}" 2>/dev/null); then
        :
    else
        expiry_ts=""
    fi

    if [[ -z "${expiry_ts}" ]]; then
        jq -n \
            --arg domain "${target_domain}" \
            --arg cert_path "${cert_path}" \
            --arg source "${source_type}" \
            '{found: true, domain: $domain, cert_path: $cert_path, source: $source, status: "parse_error"}'
        return 0
    fi

    now_ts=$(date +%s)
    rem_sec=$((expiry_ts - now_ts))
    local threshold_days=${sslRenewalThresholdDays:-7}
    if ((rem_sec <= 0)); then
        rem_days=0
        expired=true
        needs_renewal=true
        status_str="expired"
    else
        rem_days=$(((rem_sec + 86399) / 86400))
        expired=false
        if ((rem_sec <= threshold_days * 86400)); then
            needs_renewal=true
            status_str="expiring_soon"
        else
            needs_renewal=false
            status_str="valid"
        fi
    fi

    local not_after_iso
    not_after_iso=$(date -u -d "@${expiry_ts}" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || printf '%s' "${not_after}")

    jq -n \
        --arg domain "${target_domain}" \
        --arg acme_domain "${acme_domain}" \
        --arg cert_path "${cert_path}" \
        --arg key_path "${key_path}" \
        --arg source "${source_type}" \
        --arg status "${status_str}" \
        --arg not_after "${not_after_iso}" \
        --arg subject "${subject}" \
        --arg issuer "${issuer}" \
        --argjson remaining_days "${rem_days}" \
        --argjson expired "${expired}" \
        --argjson needs_renewal "${needs_renewal}" \
        '{
            found: true,
            domain: $domain,
            acme_domain: $acme_domain,
            source: $source,
            status: $status,
            cert_path: $cert_path,
            key_path: $key_path,
            not_after: $not_after,
            remaining_days: $remaining_days,
            expired: $expired,
            needs_renewal: $needs_renewal,
            subject: $subject,
            issuer: $issuer
        }'
}

is_process_running() {
    local pattern=$1
    if pgrep -f "${pattern}" >/dev/null 2>&1; then
        printf 'true'
    else
        printf 'false'
    fi
}

# ==============================================================================
# Subcommand: preflight
# ==============================================================================

cmd_preflight() {
    CURRENT_CMD="preflight"
    local domain_arg=""
    local ports_arg=""
    local skip_port_check=false
    local skip_ip_check=false

    while (($# > 0)); do
        case "$1" in
            --domain) domain_arg=${2:-}; shift 2 ;;
            --ports) ports_arg=${2:-}; shift 2 ;;
            --skip-port-check) skip_port_check=true; shift ;;
            --skip-ip-check) skip_ip_check=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for preflight: $1" ;;
        esac
    done

    local is_root=false
    [[ "$(id -u)" -eq 0 ]] && is_root=true

    local os_id="unknown" os_version="unknown" arch
    arch=$(uname -m)
    if [[ -f /etc/os-release ]]; then
        os_id=$(awk -F= '/^ID=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)
        os_version=$(awk -F= '/^VERSION_ID=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)
    fi

    local has_jq=false has_curl=false has_openssl=false has_nginx=false has_acme=false init_system="unknown"
    command -v jq >/dev/null 2>&1 && has_jq=true
    command -v curl >/dev/null 2>&1 && has_curl=true
    command -v openssl >/dev/null 2>&1 && has_openssl=true
    command -v nginx >/dev/null 2>&1 && has_nginx=true
    [[ -x "${V2RAY_AGENT_ACME_DIR}/acme.sh" ]] && has_acme=true
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        init_system="systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        init_system="openrc"
    fi

    local tcp_cc="unknown" qdisc="unknown" bbr_enabled=false
    [[ -r /proc/sys/net/ipv4/tcp_congestion_control ]] && tcp_cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control)
    [[ -r /proc/sys/net/core/default_qdisc ]] && qdisc=$(cat /proc/sys/net/core/default_qdisc)
    [[ "${tcp_cc}" == "bbr" ]] && bbr_enabled=true

    local ipv4="" ipv6=""
    if [[ "${skip_ip_check}" == false && "${has_curl}" == true ]]; then
        ipv4=$(curl -4 -fsS --max-time 3 https://api.ipify.org 2>/dev/null || true)
        ipv6=$(curl -6 -fsS --max-time 3 https://api64.ipify.org 2>/dev/null || true)
    fi

    local warnings='[]'
    local errors='[]'

    if [[ "${is_root}" == false ]]; then
        warnings=$(jq --arg w "Not running as root; mutating commands require root privileges" '. + [$w]' <<<"${warnings}")
    fi
    if [[ "${has_curl}" == false ]]; then
        errors=$(jq --arg e "Missing required dependency: curl" '. + [$e]' <<<"${errors}")
    fi
    if [[ "${has_openssl}" == false ]]; then
        errors=$(jq --arg e "Missing required dependency: openssl" '. + [$e]' <<<"${errors}")
    fi
    if [[ "${bbr_enabled}" == false ]]; then
        warnings=$(jq --arg w "TCP BBR is not enabled (current: ${tcp_cc})" '. + [$w]' <<<"${warnings}")
    fi

    local dns_json=null
    if [[ -n "${domain_arg}" ]]; then
        local resolved_ips=()
        if command -v getent >/dev/null 2>&1; then
            while IFS= read -r ip; do
                [[ -n "${ip}" ]] && resolved_ips+=("${ip}")
            done < <(getent ahosts "${domain_arg}" 2>/dev/null | awk '{print $1}' | sort -u)
        fi
        local ips_json='[]'
        local matches_host=false
        for ip in "${resolved_ips[@]}"; do
            ips_json=$(jq --arg ip "${ip}" '. + [$ip]' <<<"${ips_json}")
            if [[ -n "${ipv4}" && "${ip}" == "${ipv4}" ]] || [[ -n "${ipv6}" && "${ip}" == "${ipv6}" ]]; then
                matches_host=true
            fi
        done
        if ((${#resolved_ips[@]} == 0)); then
            warnings=$(jq --arg w "Domain ${domain_arg} did not resolve locally (OK if using Cloudflare DNS API / NAT CNAME not yet created)" '. + [$w]' <<<"${warnings}")
        elif [[ "${skip_ip_check}" == false && "${matches_host}" == false ]]; then
            warnings=$(jq --arg w "Domain ${domain_arg} resolves to $(jq -r 'join(",")' <<<"${ips_json}"), which differs from host public IP (expected for NAT VPS or proxied CDN)" '. + [$w]' <<<"${warnings}")
        fi
        dns_json=$(jq -n --arg domain "${domain_arg}" --argjson ips "${ips_json}" --argjson matches_host "${matches_host}" \
            '{domain: $domain, resolved_ips: $ips, matches_host_ip: $matches_host}')
    fi

    local ports_json='[]'
    if [[ -n "${ports_arg}" && "${skip_port_check}" == false ]]; then
        local IFS=','
        local p
        for p in ${ports_arg}; do
            p=$(printf '%s' "${p}" | tr -d '[:space:]')
            [[ -z "${p}" ]] && continue
            if ! isValidXHTTPTLSPort "${p}"; then
                errors=$(jq --arg e "Invalid port number: ${p}" '. + [$e]' <<<"${errors}")
                continue
            fi
            local in_use=false holder=""
            if command -v ss >/dev/null 2>&1; then
                holder=$(ss -tulnp 2>/dev/null | awk -v port=":${p}" '$5 ~ (port "$") {print $1 " " $5 " " $7}' | head -n 1 || true)
                [[ -n "${holder}" ]] && in_use=true
            fi
            ports_json=$(jq --argjson port "${p}" --argjson in_use "${in_use}" --arg holder "${holder}" \
                '. + [{port: $port, in_use: $in_use, holder: (if $holder == "" then null else $holder end)}]' <<<"${ports_json}")
            if [[ "${in_use}" == true ]]; then
                warnings=$(jq --arg w "Port ${p} is currently in use (${holder})" '. + [$w]' <<<"${warnings}")
            fi
        done
    fi

    local ready=true
    if [[ "$(jq 'length' <<<"${errors}")" -gt 0 ]]; then
        ready=false
    fi

    local data
    data=$(jq -n \
        --argjson ready "${ready}" \
        --argjson is_root "${is_root}" \
        --arg os_id "${os_id}" \
        --arg os_version "${os_version}" \
        --arg arch "${arch}" \
        --arg init_system "${init_system}" \
        --argjson has_jq "${has_jq}" \
        --argjson has_curl "${has_curl}" \
        --argjson has_openssl "${has_openssl}" \
        --argjson has_nginx "${has_nginx}" \
        --argjson has_acme "${has_acme}" \
        --arg tcp_cc "${tcp_cc}" \
        --arg qdisc "${qdisc}" \
        --argjson bbr_enabled "${bbr_enabled}" \
        --arg ipv4 "${ipv4}" \
        --arg ipv6 "${ipv6}" \
        --argjson dns "${dns_json}" \
        --argjson ports "${ports_json}" \
        --argjson warnings "${warnings}" \
        --argjson errors "${errors}" \
        '{
            ready: $ready,
            is_root: $is_root,
            system: {os: $os_id, version: $os_version, arch: $arch, init: $init_system},
            dependencies: {jq: $has_jq, curl: $has_curl, openssl: $has_openssl, nginx: $has_nginx, acme_sh: $has_acme},
            network: {
                tcp_congestion_control: $tcp_cc,
                default_qdisc: $qdisc,
                bbr_enabled: $bbr_enabled,
                public_ipv4: (if $ipv4 == "" then null else $ipv4 end),
                public_ipv6: (if $ipv6 == "" then null else $ipv6 end)
            },
            dns: $dns,
            ports: $ports,
            warnings: $warnings,
            errors: $errors
        }')

    if [[ "${ready}" == true ]]; then
        json_ok "${data}"
        return 0
    else
        json_err "${EXIT_PREFLIGHT}" "ERR_PREFLIGHT" "Preflight checks failed" "${data}"
    fi
}

# ==============================================================================
# Subcommand: status
# ==============================================================================

cmd_status() {
    CURRENT_CMD="status"
    while (($# > 0)); do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for status: $1" ;;
        esac
    done

    detect_install_state
    local installed=false
    [[ "${CLI_MAIN_CORE}" != "none" ]] && installed=true

    local xray_installed=false sb_installed=false nginx_installed=false
    [[ -x "${V2RAY_AGENT_ROOT}/xray/xray" || -n "${CLI_XRAY_CONF_DIR}" ]] && xray_installed=true
    [[ -x "${V2RAY_AGENT_ROOT}/sing-box/sing-box" || -n "${CLI_SB_CONF_DIR}" ]] && sb_installed=true
    command -v nginx >/dev/null 2>&1 && nginx_installed=true

    local xray_running sb_running nginx_running
    xray_running=$(is_process_running "xray/xray")
    sb_running=$(is_process_running "sing-box/sing-box")
    nginx_running=$(is_process_running "nginx: master")

    # 1. XHTTP+TLS (protocol 14)
    local xhttp_inbound="${V2RAY_AGENT_ROOT}/xray/conf/14_VLESS_XHTTP_TLS_inbounds.json"
    local xhttp_ep_file="${V2RAY_AGENT_ROOT}/xhttp_tls.json"
    local xhttp_json='{"enabled":false}'
    if [[ -f "${xhttp_inbound}" ]]; then
        local listen_port entry_mode eff_path eff_sni adv_addr adv_port alpn ep_count
        listen_port=$(getXHTTPTLSListenPort "${xhttp_inbound}" 2>/dev/null || true)
        entry_mode=$(getXHTTPTLSEntryMode "${xhttp_inbound}" 2>/dev/null || true)
        eff_path=$(get_effective_xhttp_path)
        eff_sni=$(get_effective_xhttp_sni)
        adv_addr="${eff_sni}"
        adv_port="${listen_port}"
        alpn=$(jq -r '[.inbounds[].streamSettings.tlsSettings.alpn[]?] | unique | join(",")' "${xhttp_inbound}" 2>/dev/null || printf 'h2')
        ep_count=0
        if [[ -s "${xhttp_ep_file}" ]]; then
            local ep_mode ep_addr ep_port ep_alpn
            ep_mode=$(jq -r '.entry_mode // empty' "${xhttp_ep_file}" 2>/dev/null || true)
            ep_addr=$(jq -r '.advertise_address // empty' "${xhttp_ep_file}" 2>/dev/null || true)
            ep_port=$(jq -r '.advertise_port // empty' "${xhttp_ep_file}" 2>/dev/null || true)
            ep_alpn=$(jq -r '.alpn // empty' "${xhttp_ep_file}" 2>/dev/null || true)
            [[ -n "${ep_mode}" ]] && entry_mode="${ep_mode}"
            [[ -n "${ep_addr}" ]] && adv_addr="${ep_addr}"
            [[ -n "${ep_port}" ]] && adv_port="${ep_port}"
            [[ -n "${ep_alpn}" ]] && alpn="${ep_alpn}"
            ep_count=$(jq '.endpoints // [] | length' "${xhttp_ep_file}" 2>/dev/null || printf '0')
        fi
        xhttp_json=$(jq -n \
            --arg entry_mode "${entry_mode:-direct}" \
            --argjson listen_port "${listen_port:-0}" \
            --arg advertise_address "${adv_addr}" \
            --argjson advertise_port "${adv_port:-0}" \
            --arg sni "${eff_sni}" \
            --arg alpn "${alpn:-h2}" \
            --arg effective_path "${eff_path}" \
            --argjson custom_endpoints_count "${ep_count}" \
            '{
                enabled: true,
                core: "xray",
                entry_mode: $entry_mode,
                listen_port: $listen_port,
                advertise_address: (if $advertise_address == "" then null else $advertise_address end),
                advertise_port: $advertise_port,
                sni: (if $sni == "" then null else $sni end),
                alpn: $alpn,
                effective_path: (if $effective_path == "" then null else $effective_path end),
                custom_endpoints_count: $custom_endpoints_count
            }')
    fi

    # 2. Reality+Vision (protocol 7)
    local rv_json='{"enabled":false}'
    local xray_rv="${V2RAY_AGENT_ROOT}/xray/conf/07_VLESS_vision_reality_inbounds.json"
    local sb_rv="${V2RAY_AGENT_ROOT}/sing-box/conf/config/07_VLESS_vision_reality_inbounds.json"
    if [[ -f "${xray_rv}" ]]; then
        local rv_port rv_sni rv_target rv_pub
        rv_port=$(jq -r '.inbounds[0].port // 0' "${xray_rv}" 2>/dev/null || printf '0')
        rv_sni=$(jq -r '.inbounds[1].streamSettings.realitySettings.serverNames[0] // .inbounds[0].streamSettings.realitySettings.serverNames[0] // empty' "${xray_rv}" 2>/dev/null || true)
        rv_target=$(jq -r '.inbounds[1].streamSettings.realitySettings.target // .inbounds[0].streamSettings.realitySettings.target // empty' "${xray_rv}" 2>/dev/null || true)
        rv_pub=$(jq -r '.inbounds[1].streamSettings.realitySettings.publicKey // .inbounds[0].streamSettings.realitySettings.publicKey // empty' "${xray_rv}" 2>/dev/null || true)
        rv_json=$(jq -n \
            --argjson listen_port "${rv_port:-0}" \
            --arg sni "${rv_sni}" \
            --arg target "${rv_target}" \
            --arg pub "$(mask_secret "${rv_pub}")" \
            --argjson has_pub "$([[ -n "${rv_pub}" ]] && echo true || echo false)" \
            '{
                enabled: true,
                core: "xray",
                listen_port: $listen_port,
                sni: (if $sni == "" then null else $sni end),
                target: (if $target == "" then null else $target end),
                public_key_present: $has_pub,
                public_key: (if $pub == "" then null else $pub end)
            }')
    elif [[ -f "${sb_rv}" ]]; then
        local rv_port rv_sni rv_target rv_pub=""
        rv_port=$(jq -r '.inbounds[0].listen_port // 0' "${sb_rv}" 2>/dev/null || printf '0')
        rv_sni=$(jq -r '.inbounds[0].tls.server_name // empty' "${sb_rv}" 2>/dev/null || true)
        rv_target=$(jq -r '(.inbounds[0].tls.reality.handshake.server // "") + ":" + ((.inbounds[0].tls.reality.handshake.server_port // "") | tostring)' "${sb_rv}" 2>/dev/null || true)
        if [[ -f "${V2RAY_AGENT_ROOT}/sing-box/conf/config/reality_key" ]]; then
            rv_pub=$(awk -F':' '/publicKey/{print $2}' "${V2RAY_AGENT_ROOT}/sing-box/conf/config/reality_key" | tr -d '[:space:]' || true)
        fi
        rv_json=$(jq -n \
            --argjson listen_port "${rv_port:-0}" \
            --arg sni "${rv_sni}" \
            --arg target "${rv_target}" \
            --arg pub "$(mask_secret "${rv_pub}")" \
            --argjson has_pub "$([[ -n "${rv_pub}" ]] && echo true || echo false)" \
            '{
                enabled: true,
                core: "sing-box",
                listen_port: $listen_port,
                sni: (if $sni == "" then null else $sni end),
                target: (if $target == ":" then null else $target end),
                public_key_present: $has_pub,
                public_key: (if $pub == "" then null else $pub end)
            }')
    fi

    # 3. TUIC (protocol 9, sing-box)
    local tuic_json='{"enabled":false}'
    local sb_tuic="${V2RAY_AGENT_ROOT}/sing-box/conf/config/09_tuic_inbounds.json"
    if [[ -f "${sb_tuic}" ]]; then
        local tuic_port tuic_cc tuic_sni
        tuic_port=$(jq -r '.inbounds[0].listen_port // 0' "${sb_tuic}" 2>/dev/null || printf '0')
        tuic_cc=$(jq -r '.inbounds[0].congestion_control // "bbr"' "${sb_tuic}" 2>/dev/null || printf 'bbr')
        tuic_sni=$(jq -r '.inbounds[0].tls.server_name // empty' "${sb_tuic}" 2>/dev/null || true)
        tuic_json=$(jq -n \
            --argjson listen_port "${tuic_port:-0}" \
            --arg cc "${tuic_cc}" \
            --arg sni "${tuic_sni}" \
            '{
                enabled: true,
                core: "sing-box",
                listen_port: $listen_port,
                congestion_control: $cc,
                sni: (if $sni == "" then null else $sni end)
            }')
    fi

    # 4. AnyTLS (protocol 13, sing-box)
    local anytls_json='{"enabled":false}'
    local sb_anytls="${V2RAY_AGENT_ROOT}/sing-box/conf/config/13_anytls_inbounds.json"
    if [[ -f "${sb_anytls}" ]]; then
        local anytls_port anytls_sni
        anytls_port=$(jq -r '.inbounds[0].listen_port // 0' "${sb_anytls}" 2>/dev/null || printf '0')
        anytls_sni=$(jq -r '.inbounds[0].tls.server_name // empty' "${sb_anytls}" 2>/dev/null || true)
        anytls_json=$(jq -n \
            --argjson listen_port "${anytls_port:-0}" \
            --arg sni "${anytls_sni}" \
            '{
                enabled: true,
                core: "sing-box",
                listen_port: $listen_port,
                sni: (if $sni == "" then null else $sni end)
            }')
    fi

    # 5. VLESS+WS+TLS (protocol 1, sing-box)
    local ws_json='{"enabled":false}'
    local sb_ws="${V2RAY_AGENT_ROOT}/sing-box/conf/config/03_VLESS_WS_inbounds.json"
    if [[ -f "${sb_ws}" ]]; then
        local ws_port ws_sni ws_path
        ws_port=$(jq -r '.inbounds[0].listen_port // 0' "${sb_ws}" 2>/dev/null || printf '0')
        ws_sni=$(jq -r '.inbounds[0].tls.server_name // empty' "${sb_ws}" 2>/dev/null || true)
        ws_path=$(jq -r '.inbounds[0].transport.path // empty' "${sb_ws}" 2>/dev/null || true)
        ws_json=$(jq -n \
            --argjson listen_port "${ws_port:-0}" \
            --arg sni "${ws_sni}" \
            --arg path "${ws_path}" \
            '{
                enabled: true,
                core: "sing-box",
                listen_port: $listen_port,
                sni: (if $sni == "" then null else $sni end),
                effective_path: (if $path == "" then null else $path end)
            }')
    fi

    # 6. Hysteria2 (protocol 6, sing-box or xray)
    local hy2_json='{"enabled":false}'
    local sb_hy2="${V2RAY_AGENT_ROOT}/sing-box/conf/config/06_hysteria2_inbounds.json"
    local xr_hy2="${V2RAY_AGENT_ROOT}/xray/conf/06_hysteria2_inbounds.json"
    if [[ -f "${sb_hy2}" ]]; then
        local hy2_port hy2_sni hy2_up hy2_down
        hy2_port=$(jq -r '.inbounds[0].listen_port // 0' "${sb_hy2}" 2>/dev/null || printf '0')
        hy2_sni=$(jq -r '.inbounds[0].tls.server_name // empty' "${sb_hy2}" 2>/dev/null || true)
        hy2_up=$(jq -r '.inbounds[0].up_mbps // 0' "${sb_hy2}" 2>/dev/null || printf '0')
        hy2_down=$(jq -r '.inbounds[0].down_mbps // 0' "${sb_hy2}" 2>/dev/null || printf '0')
        hy2_json=$(jq -n \
            --argjson listen_port "${hy2_port:-0}" \
            --arg sni "${hy2_sni}" \
            --argjson up_mbps "${hy2_up:-0}" \
            --argjson down_mbps "${hy2_down:-0}" \
            '{
                enabled: true,
                core: "sing-box",
                listen_port: $listen_port,
                sni: (if $sni == "" then null else $sni end),
                up_mbps: $up_mbps,
                down_mbps: $down_mbps
            }')
    elif [[ -f "${xr_hy2}" ]]; then
        local hy2_port
        hy2_port=$(jq -r '.inbounds[0].port // 0' "${xr_hy2}" 2>/dev/null || printf '0')
        hy2_json=$(jq -n --argjson listen_port "${hy2_port:-0}" \
            '{enabled: true, core: "xray", listen_port: $listen_port}')
    fi

    # Collect all installed inbound filenames for visibility
    local all_inbounds='[]'
    local dir f
    for dir in "${V2RAY_AGENT_ROOT}/xray/conf" "${V2RAY_AGENT_ROOT}/sing-box/conf/config"; do
        [[ -d "${dir}" ]] || continue
        while IFS= read -r f; do
            all_inbounds=$(jq --arg name "$(basename "${f}" .json)" '. + [$name] | unique' <<<"${all_inbounds}")
        done < <(find "${dir}" -maxdepth 1 -type f -name '*_inbounds.json' | sort)
    done

    # Subscribe info
    readNginxSubscribe 2>/dev/null || true
    local sub_enabled=false
    [[ -n "${subscribePort:-}" ]] && sub_enabled=true

    # Cert summary
    local cert_json
    cert_json=$(build_cert_status_json "")

    # Users count
    local users_count=0
    if [[ "${installed}" == true ]]; then
        local users_json
        if users_json=$(collectAccountUsers 2>/dev/null); then
            users_count=$(jq 'length' <<<"${users_json}")
        fi
    fi

    local data
    data=$(jq -n \
        --argjson installed "${installed}" \
        --arg main_core "${CLI_MAIN_CORE}" \
        --argjson coexistence "${CLI_COEXISTENCE}" \
        --argjson xray_installed "${xray_installed}" \
        --argjson xray_running "${xray_running}" \
        --argjson sb_installed "${sb_installed}" \
        --argjson sb_running "${sb_running}" \
        --argjson nginx_installed "${nginx_installed}" \
        --argjson nginx_running "${nginx_running}" \
        --argjson xhttp_tls "${xhttp_json}" \
        --argjson reality_vision "${rv_json}" \
        --argjson tuic "${tuic_json}" \
        --argjson anytls "${anytls_json}" \
        --argjson vless_ws "${ws_json}" \
        --argjson hysteria2 "${hy2_json}" \
        --argjson all_inbounds "${all_inbounds}" \
        --argjson sub_enabled "${sub_enabled}" \
        --arg sub_port "${subscribePort:-}" \
        --arg sub_type "${subscribeType:-}" \
        --arg sub_domain "${subscribeDomain:-}" \
        --argjson cert "${cert_json}" \
        --argjson users_count "${users_count}" \
        '{
            installed: $installed,
            main_core: $main_core,
            coexistence: $coexistence,
            services: {
                xray: {installed: $xray_installed, running: $xray_running},
                sing_box: {installed: $sb_installed, running: $sb_running},
                nginx: {installed: $nginx_installed, running: $nginx_running}
            },
            protocols: {
                xhttp_tls: $xhttp_tls,
                reality_vision: $reality_vision,
                tuic: $tuic,
                anytls: $anytls,
                vless_ws: $vless_ws,
                hysteria2: $hysteria2,
                all_inbounds: $all_inbounds
            },
            subscribe: {
                enabled: $sub_enabled,
                port: (if $sub_enabled and $sub_port != "" then ($sub_port | tonumber) else null end),
                type: (if $sub_enabled and $sub_type != "" then $sub_type else null end),
                domain: (if $sub_enabled and $sub_domain != "" then $sub_domain else null end)
            },
            cert: $cert,
            users_count: $users_count
        }')

    json_ok "${data}"
}

# ==============================================================================
# Subcommand: xhttp (list | add | delete)
# ==============================================================================

cmd_xhttp() {
    local action=${1:-}
    [[ -n "${action}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "xhttp requires a subcommand: list | add | delete"
    shift
    case "${action}" in
        list) cmd_xhttp_list "$@" ;;
        add) cmd_xhttp_add "$@" ;;
        delete) cmd_xhttp_delete "$@" ;;
        -h|--help) usage; exit 0 ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown xhttp subcommand: ${action}" ;;
    esac
}

cmd_xhttp_list() {
    CURRENT_CMD="xhttp.list"
    while (($# > 0)); do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for xhttp list: $1" ;;
        esac
    done

    local ep_file="${V2RAY_AGENT_ROOT}/xhttp_tls.json"
    if [[ ! -s "${ep_file}" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "XHTTP TLS config not found at ${ep_file}"
    fi

    local eff_path eff_sni
    eff_path=$(get_effective_xhttp_path)
    eff_sni=$(get_effective_xhttp_sni)

    local data
    data=$(jq \
        --arg eff_path "${eff_path}" \
        --arg eff_sni "${eff_sni}" \
        '{
            entry_mode: (.entry_mode // "direct"),
            listen_port: (.listen_port // null),
            advertise_address: (.advertise_address // null),
            advertise_port: (.advertise_port // null),
            alpn: (.alpn // "h2"),
            sni: (if $eff_sni == "" then (.advertise_address // null) else $eff_sni end),
            effective_path: (if $eff_path == "" then null else $eff_path end),
            endpoints: ((.endpoints // []) | to_entries | map(.value + {index: (.key + 1)}))
        }' "${ep_file}")

    json_ok "${data}"
}

cmd_xhttp_add() {
    CURRENT_CMD="xhttp.add"
    local name="" address="" port="443" mode="packet-up" alpn="h2" sni="" host=""
    local dl_address="" dl_port="443" dl_sni="" dl_path="" dl_alpn="h2"
    local replace=false do_publish=false

    while (($# > 0)); do
        case "$1" in
            --name) name=${2:-}; shift 2 ;;
            --address) address=${2:-}; shift 2 ;;
            --port) port=${2:-}; shift 2 ;;
            --mode) mode=${2:-}; shift 2 ;;
            --alpn) alpn=${2:-}; shift 2 ;;
            --sni) sni=${2:-}; shift 2 ;;
            --host) host=${2:-}; shift 2 ;;
            --dl-address) dl_address=${2:-}; shift 2 ;;
            --dl-port) dl_port=${2:-}; shift 2 ;;
            --dl-sni) dl_sni=${2:-}; shift 2 ;;
            --dl-path) dl_path=${2:-}; shift 2 ;;
            --dl-alpn) dl_alpn=${2:-}; shift 2 ;;
            --replace) replace=true; shift ;;
            --publish) do_publish=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for xhttp add: $1" ;;
        esac
    done

    local ep_file="${V2RAY_AGENT_ROOT}/xhttp_tls.json"
    if [[ ! -s "${ep_file}" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "XHTTP TLS config not found at ${ep_file}; install VLESS+XHTTP+TLS first"
    fi

    [[ -n "${name}" && -n "${address}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "--name and --address are required"
    isValidXHTTPTLSPort "${port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --port: ${port}"
    case "${mode}" in
        packet-up|stream-up|auto) ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --mode: ${mode} (expected packet-up|stream-up|auto)" ;;
    esac
    case "${alpn}" in
        h2|h3|h2,h3) ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --alpn: ${alpn} (expected h2|h3|h2,h3)" ;;
    esac

    if [[ -z "${sni}" ]]; then
        sni=$(get_effective_xhttp_sni)
    fi
    [[ -z "${host}" ]] && host="${sni}"

    local default_xmux
    default_xmux=$(defaultXHTTPTLSXMuxJSON)

    local download_json="null"
    if [[ -n "${dl_address}" ]]; then
        isValidXHTTPTLSPort "${dl_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --dl-port: ${dl_port}"
        case "${dl_alpn}" in
            h2|h3|h2,h3) ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --dl-alpn: ${dl_alpn}" ;;
        esac
        [[ -z "${dl_sni}" ]] && dl_sni="${sni}"
        if [[ -z "${dl_path}" ]]; then
            dl_path=$(get_effective_xhttp_path)
            [[ -z "${dl_path}" ]] && dl_path="/xHTTP"
        elif [[ "${dl_path:0:1}" != "/" ]]; then
            dl_path="/${dl_path}"
        fi
        download_json=$(jq -n \
            --arg address "${dl_address}" \
            --argjson port "${dl_port}" \
            --arg sni "${dl_sni}" \
            --arg path "${dl_path}" \
            --arg alpn "${dl_alpn}" \
            --argjson xmux "${default_xmux}" \
            '{
                address: $address,
                port: $port,
                network: "xhttp",
                security: "tls",
                tlsSettings: {serverName: $sni, alpn: ($alpn | split(","))},
                xhttpSettings: {path: $path, host: $sni, extra: {xmux: $xmux}}
            }')
    fi

    local new_ep
    new_ep=$(jq -n \
        --arg name "${name}" \
        --arg address "${address}" \
        --argjson port "${port}" \
        --arg mode "${mode}" \
        --arg alpn "${alpn}" \
        --arg sni "${sni}" \
        --arg host "${host}" \
        --argjson xmux "${default_xmux}" \
        --argjson download "${download_json}" \
        '{name: $name, address: $address, port: $port, mode: $mode, alpn: $alpn, sni: $sni, host: $host, xmux: $xmux} +
         (if $download == null then {} else {download_settings: $download} end)')

    local existing_count
    existing_count=$(jq --arg name "${name}" '[(.endpoints // [])[] | select(.name == $name)] | length' "${ep_file}")
    if ((existing_count > 0)) && [[ "${replace}" == false ]]; then
        json_err "${EXIT_ARGS}" "ERR_ALREADY_EXISTS" "Endpoint '${name}' already exists (pass --replace to overwrite)"
    fi

    local updated_json
    if [[ "${replace}" == true && "${existing_count}" -gt 0 ]]; then
        updated_json=$(jq --arg name "${name}" --argjson ep "${new_ep}" \
            '.endpoints = ((.endpoints // []) | map(if .name == $name then $ep else . end))' "${ep_file}")
    else
        updated_json=$(jq --argjson ep "${new_ep}" \
            '.endpoints = ((.endpoints // []) + [$ep])' "${ep_file}")
    fi

    local published=false
    if [[ "${DRY_RUN}" == false ]]; then
        local tmp
        tmp=$(mktemp "$(dirname "${ep_file}")/.xhttp_tls.cli.XXXXXX")
        if ! printf '%s\n' "${updated_json}" >"${tmp}" || ! mv -f "${tmp}" "${ep_file}"; then
            rm -f "${tmp}"
            json_err "${EXIT_RUNTIME}" "ERR_WRITE_FAILED" "Failed to update ${ep_file}"
        fi
        if [[ "${do_publish}" == true ]]; then
            publish_subscriptions_internal || json_err "${EXIT_RUNTIME}" "ERR_PUBLISH_FAILED" "Endpoint saved, but subscription republish failed"
            published=true
        fi
    fi

    local action_taken="added"
    [[ "${replace}" == true && "${existing_count}" -gt 0 ]] && action_taken="replaced"

    local data
    data=$(jq -n \
        --argjson dry_run "${DRY_RUN}" \
        --arg action "${action_taken}" \
        --argjson published "${published}" \
        --argjson endpoint "${new_ep}" \
        --argjson total_endpoints "$(jq '.endpoints | length' <<<"${updated_json}")" \
        '{dry_run: $dry_run, action: $action, published: $published, endpoint: $endpoint, total_endpoints: $total_endpoints}')

    json_ok "${data}"
}

cmd_xhttp_delete() {
    CURRENT_CMD="xhttp.delete"
    local name="" index="" do_publish=false

    while (($# > 0)); do
        case "$1" in
            --name) name=${2:-}; shift 2 ;;
            --index) index=${2:-}; shift 2 ;;
            --publish) do_publish=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for xhttp delete: $1" ;;
        esac
    done

    if [[ -n "${name}" && -n "${index}" ]] || [[ -z "${name}" && -z "${index}" ]]; then
        json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Provide exactly one of --name or --index"
    fi

    local ep_file="${V2RAY_AGENT_ROOT}/xhttp_tls.json"
    if [[ ! -s "${ep_file}" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "XHTTP TLS config not found at ${ep_file}"
    fi

    local count removed_ep updated_json
    count=$(jq '.endpoints // [] | length' "${ep_file}")

    if [[ -n "${index}" ]]; then
        if [[ ! "${index}" =~ ^[0-9]+$ ]] || ((index < 1 || index > count)); then
            json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "Endpoint index ${index} out of range (1..${count})"
        fi
        removed_ep=$(jq --argjson i "$((index - 1))" '.endpoints[$i]' "${ep_file}")
        updated_json=$(jq --argjson i "$((index - 1))" 'del(.endpoints[$i])' "${ep_file}")
    else
        removed_ep=$(jq --arg name "${name}" '[(.endpoints // [])[] | select(.name == $name)][0] // null' "${ep_file}")
        if [[ "${removed_ep}" == "null" ]]; then
            json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "Endpoint '${name}' not found"
        fi
        updated_json=$(jq --arg name "${name}" '.endpoints = [(.endpoints // [])[] | select(.name != $name)]' "${ep_file}")
    fi

    local published=false
    if [[ "${DRY_RUN}" == false ]]; then
        local tmp
        tmp=$(mktemp "$(dirname "${ep_file}")/.xhttp_tls.cli.XXXXXX")
        if ! printf '%s\n' "${updated_json}" >"${tmp}" || ! mv -f "${tmp}" "${ep_file}"; then
            rm -f "${tmp}"
            json_err "${EXIT_RUNTIME}" "ERR_WRITE_FAILED" "Failed to update ${ep_file}"
        fi
        if [[ "${do_publish}" == true ]]; then
            publish_subscriptions_internal || json_err "${EXIT_RUNTIME}" "ERR_PUBLISH_FAILED" "Endpoint deleted, but subscription republish failed"
            published=true
        fi
    fi

    local data
    data=$(jq -n \
        --argjson dry_run "${DRY_RUN}" \
        --argjson published "${published}" \
        --argjson removed "${removed_ep}" \
        --argjson remaining_endpoints "$(jq '.endpoints // [] | length' <<<"${updated_json}")" \
        '{dry_run: $dry_run, published: $published, removed: $removed, remaining_endpoints: $remaining_endpoints}')

    json_ok "${data}"
}

# ==============================================================================
# Subcommand: sub (export | publish)
# ==============================================================================

publish_subscriptions_internal() {
    detect_install_state
    [[ "${CLI_MAIN_CORE}" != "none" ]] || return 1
    run_lib_quiet readInstallType || true
    run_lib_quiet readInstallProtocolType || true
    run_lib_quiet readNginxSubscribe || true
    local rc=0
    set +u +o pipefail
    showAccounts 1 >/dev/null 2>&1 || rc=$?
    set -u -o pipefail
    [[ "${rc}" -eq 0 ]] || return "${rc}"
    if [[ -n "${subscribePort:-}" ]]; then
        set +u +o pipefail
        subscribe false >/dev/null 2>&1 || rc=$?
        set -u -o pipefail
        [[ "${rc}" -eq 0 ]] || return "${rc}"
    fi
    return 0
}

cmd_sub() {
    local action=${1:-}
    [[ -n "${action}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "sub requires a subcommand: export | urls | publish | enable | disable"
    shift
    case "${action}" in
        export) cmd_sub_export "$@" ;;
        urls) cmd_sub_urls "$@" ;;
        publish) cmd_sub_publish "$@" ;;
        enable) cmd_sub_enable "$@" ;;
        disable) cmd_sub_disable "$@" ;;
        -h|--help) usage; exit 0 ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown sub subcommand: ${action}" ;;
    esac
}

uri_matches_protocol() {
    local uri=$1 proto=$2
    case "${proto}" in
        all) return 0 ;;
        xhttp_tls)
            [[ "${uri}" == vless://* && "${uri}" == *"type=xhttp"* && "${uri}" == *"security=tls"* ]] && return 0
            return 1
            ;;
        reality_vision)
            [[ "${uri}" == vless://* && "${uri}" == *"security=reality"* && "${uri}" == *"xtls-rprx-vision"* ]] && return 0
            return 1
            ;;
        tuic)
            [[ "${uri}" == tuic://* ]] && return 0
            return 1
            ;;
        anytls)
            [[ "${uri}" == anytls://* ]] && return 0
            return 1
            ;;
        vless_ws)
            [[ "${uri}" == vless://* && "${uri}" == *"type=ws"* && "${uri}" == *"security=tls"* ]] && return 0
            return 1
            ;;
        hysteria2)
            [[ "${uri}" == hysteria2://* || "${uri}" == hy2://* ]] && return 0
            return 1
            ;;
        *) return 1 ;;
    esac
}

redact_uri_entry() {
    local uri=$1
    local scheme="${uri%%://*}"
    local tag=""
    [[ "${uri}" == *"#"* ]] && tag="${uri##*#}"
    if [[ "${SHOW_SECRETS}" == true ]]; then
        jq -n --arg scheme "${scheme}" --arg tag "${tag}" --arg uri "${uri}" \
            '{scheme: $scheme, tag: $tag, uri: $uri}'
    else
        jq -n --arg scheme "${scheme}" --arg tag "${tag}" \
            '{scheme: $scheme, tag: $tag, uri: "[REDACTED: pass --show-secrets to reveal]"}'
    fi
}

cmd_sub_export() {
    CURRENT_CMD="sub.export"
    local user_filter="" format="uri" protocol="all"

    while (($# > 0)); do
        case "$1" in
            --user) user_filter=${2:-}; shift 2 ;;
            --format) format=${2:-}; shift 2 ;;
            --protocol) protocol=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for sub export: $1" ;;
        esac
    done

    case "${format}" in
        uri|clash|singbox|all) ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --format: ${format} (expected uri|clash|singbox|all)" ;;
    esac
    case "${protocol}" in
        all|xhttp_tls|reality_vision|tuic|anytls|vless_ws|hysteria2) ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --protocol: ${protocol} (expected all|xhttp_tls|reality_vision|tuic|anytls|vless_ws|hysteria2)" ;;
    esac

    local local_root="${V2RAY_AGENT_ROOT}/subscribe_local"
    local default_dir="${local_root}/default"
    if [[ ! -d "${default_dir}" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No local subscriptions found at ${default_dir}; run 'cli.sh sub publish' first"
    fi

    local users_list=()
    if [[ -n "${user_filter}" ]]; then
        if [[ ! -f "${default_dir}/${user_filter}" ]]; then
            json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "User '${user_filter}' not found in ${default_dir}"
        fi
        users_list=("${user_filter}")
    else
        local f
        while IFS= read -r f; do
            users_list+=("$(basename "${f}")")
        done < <(find "${default_dir}" -maxdepth 1 -type f | sort)
    fi

    if ((${#users_list[@]} == 0)); then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No user subscription files present in ${default_dir}"
    fi

    local results='[]'
    local u
    for u in "${users_list[@]}"; do
        local uris_json='[]'
        if [[ "${format}" == "uri" || "${format}" == "all" ]]; then
            local line
            while IFS= read -r line; do
                [[ -z "${line}" ]] && continue
                if uri_matches_protocol "${line}" "${protocol}"; then
                    local entry
                    entry=$(redact_uri_entry "${line}")
                    uris_json=$(jq --argjson e "${entry}" '. + [$e]' <<<"${uris_json}")
                fi
            done <"${default_dir}/${u}"
        fi

        local clash_content=null
        if [[ "${format}" == "clash" || "${format}" == "all" ]]; then
            local clash_file="${local_root}/clashMeta/${u}"
            if [[ -f "${clash_file}" ]]; then
                if [[ "${SHOW_SECRETS}" == true ]]; then
                    clash_content=$(jq -Rs '.' <"${clash_file}")
                else
                    clash_content=$(jq -n --argjson lines "$(wc -l <"${clash_file}")" \
                        '{redacted: true, lines: $lines, hint: "pass --show-secrets to reveal"}')
                fi
            fi
        fi

        local sb_content=null
        if [[ "${format}" == "singbox" || "${format}" == "all" ]]; then
            local sb_file="${local_root}/sing-box/${u}"
            if [[ -f "${sb_file}" ]]; then
                if [[ "${SHOW_SECRETS}" == true ]]; then
                    sb_content=$(cat "${sb_file}")
                else
                    sb_content=$(jq '{redacted: true, count: length, tags: [.[].tag? // empty]}' "${sb_file}" 2>/dev/null || echo '{"redacted":true}')
                fi
            fi
        fi

        results=$(jq \
            --arg user "${u}" \
            --argjson uris "${uris_json}" \
            --argjson clash "${clash_content}" \
            --argjson singbox "${sb_content}" \
            '. + [{user: $user, uri_count: ($uris | length), uris: $uris, clash: $clash, singbox: $singbox}]' \
            <<<"${results}")
    done

    local data
    data=$(jq -n \
        --arg format "${format}" \
        --arg protocol "${protocol}" \
        --argjson secrets_redacted "$([[ "${SHOW_SECRETS}" == true ]] && echo false || echo true)" \
        --argjson users "${results}" \
        '{format: $format, protocol: $protocol, secrets_redacted: $secrets_redacted, users: $users}')

    json_ok "${data}"
}

cmd_sub_publish() {
    CURRENT_CMD="sub.publish"
    while (($# > 0)); do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for sub publish: $1" ;;
        esac
    done

    detect_install_state
    if [[ "${CLI_MAIN_CORE}" == "none" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No v2ray-agent installation detected under ${V2RAY_AGENT_ROOT}"
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n --arg core "${CLI_MAIN_CORE}" '{dry_run: true, main_core: $core, action: "would_republish_subscriptions"}')"
        return 0
    fi

    if ! publish_subscriptions_internal; then
        json_err "${EXIT_RUNTIME}" "ERR_PUBLISH_FAILED" "Failed to regenerate/publish subscriptions"
    fi

    local published_users='[]'
    if [[ -d "${V2RAY_AGENT_ROOT}/subscribe_local/default" ]]; then
        local f
        while IFS= read -r f; do
            published_users=$(jq --arg u "$(basename "${f}")" '. + [$u]' <<<"${published_users}")
        done < <(find "${V2RAY_AGENT_ROOT}/subscribe_local/default" -maxdepth 1 -type f | sort)
    fi

    json_ok "$(jq -n --argjson users "${published_users}" '{dry_run: false, published: true, users: $users}')"
}

ensure_nginx_installed() {
    if ! command -v nginx >/dev/null 2>&1; then
        if [[ "${release}" == "alpine" ]]; then
            run_lib_quiet apk add --no-cache nginx || return 1
        elif command -v apt-get >/dev/null 2>&1; then
            run_lib_quiet apt-get update && run_lib_quiet apt-get install -y nginx || return 1
        elif command -v dnf >/dev/null 2>&1; then
            run_lib_quiet dnf install -y nginx || return 1
        elif command -v yum >/dev/null 2>&1; then
            run_lib_quiet yum install -y nginx || return 1
        else
            return 1
        fi
    fi
    command -v nginx >/dev/null 2>&1 || return 1
    if [[ -z "${V2RAY_AGENT_NGINX_CONF_DIR_EXPLICIT}" && -d /etc/nginx/http.d ]]; then
        V2RAY_AGENT_NGINX_CONF_DIR="/etc/nginx/http.d"
        nginxConfigPath="/etc/nginx/http.d/"
    fi
    return 0
}

write_nginx_http2_listen() {
    local bind_addr=$1 port=$2
    local prefix=""
    [[ -n "${bind_addr}" ]] && prefix="${bind_addr}:"
    local nginx_ver="" major=0 minor=0 patch=0
    nginx_ver=$(nginx -v 2>&1 | sed -n 's/.*nginx\/\([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' || true)
    if [[ -n "${nginx_ver}" ]]; then
        IFS='.' read -r major minor patch <<<"${nginx_ver}"
    fi
    if ((major > 1 || (major == 1 && minor > 25) || (major == 1 && minor == 25 && patch >= 1))); then
        printf 'listen %s%s ssl;\n    http2 on;' "${prefix}" "${port}"
    else
        printf 'listen %s%s ssl http2;' "${prefix}" "${port}"
    fi
}

cmd_sub_enable() {
    CURRENT_CMD="sub.enable"
    local domain_arg="" port_arg="" salt_arg=""

    while (($# > 0)); do
        case "$1" in
            --domain) domain_arg=${2:-}; shift 2 ;;
            --port) port_arg=${2:-}; shift 2 ;;
            --salt) salt_arg=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for sub enable: $1" ;;
        esac
    done

    [[ -n "${domain_arg}" ]] || domain_arg=$(detect_primary_domain)
    [[ -n "${domain_arg}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "--domain is required"
    [[ -n "${port_arg}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "--port is required"
    isValidXHTTPTLSPort "${port_arg}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --port: ${port_arg}"

    local cert_path="${V2RAY_AGENT_ROOT}/tls/${domain_arg}.crt"
    local key_path="${V2RAY_AGENT_ROOT}/tls/${domain_arg}.key"
    if [[ ! -s "${cert_path}" || ! -s "${key_path}" ]]; then
        json_err "${EXIT_PREFLIGHT}" "ERR_CERT_REQUIRED" "TLS certificate for ${domain_arg} not found at ${cert_path}"
    fi

    local conf_dir="${V2RAY_AGENT_NGINX_CONF_DIR%/}"
    local sub_conf="${conf_dir}/subscribe.conf"
    local salt_file="${V2RAY_AGENT_ROOT}/subscribe_local/subscribeSalt"

    if [[ -z "${salt_arg}" ]]; then
        if [[ -s "${salt_file}" ]]; then
            salt_arg=$(tr -d '[:space:]' <"${salt_file}")
        else
            salt_arg=$(generate_random_hex 8)
        fi
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n \
            --arg domain "${domain_arg}" \
            --argjson port "${port_arg}" \
            --arg conf "${sub_conf}" \
            '{dry_run: true, action: "would_enable_subscribe", domain: $domain, port: $port, nginx_conf: $conf}')"
        return 0
    fi

    [[ "$(id -u)" -eq 0 ]] || json_err "${EXIT_PREFLIGHT}" "ERR_NOT_ROOT" "sub enable requires root privileges"
    ensure_nginx_installed || json_err "${EXIT_RUNTIME}" "ERR_NGINX_INSTALL" "Failed to install nginx"
    conf_dir="${V2RAY_AGENT_NGINX_CONF_DIR%/}"
    sub_conf="${conf_dir}/subscribe.conf"

    mkdir -p "${conf_dir}" "${V2RAY_AGENT_ROOT}/subscribe_local" "${V2RAY_AGENT_ROOT}/subscribe" /usr/share/nginx/html
    printf '%s\n' "${salt_arg}" >"${salt_file}"
    chmod 600 "${salt_file}"

    local listen_directive
    listen_directive=$(write_nginx_http2_listen "" "${port_arg}")

    cat >"${sub_conf}" <<EOF
server {
    ${listen_directive}
    server_name ${domain_arg};
    ssl_certificate ${cert_path};
    ssl_certificate_key ${key_path};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;

    client_max_body_size 100m;
    root /usr/share/nginx/html;
    location ~ ^/s/(clashMeta|default|clashMetaProfiles|sing-box|sing-box_profiles)/(.*) {
        default_type 'text/plain; charset=utf-8';
        alias ${V2RAY_AGENT_ROOT}/subscribe/\$1/\$2;
    }
    location / {
        return 404;
    }
}
EOF

    if ! run_lib_quiet nginx -t; then
        rm -f "${sub_conf}"
        json_err "${EXIT_RUNTIME}" "ERR_NGINX_CONFIG" "nginx -t failed for ${sub_conf}; rolled back"
    fi

    run_lib_quiet bootStartup nginx || true
    run_lib_quiet handleNginx stop || true
    run_lib_quiet handleNginx start || json_err "${EXIT_RUNTIME}" "ERR_NGINX_START" "Failed to start nginx for subscribe server"

    publish_subscriptions_internal || json_err "${EXIT_RUNTIME}" "ERR_PUBLISH_FAILED" "Nginx started, but failed to publish subscription files"

    local urls='[]'
    if [[ -d "${V2RAY_AGENT_ROOT}/subscribe_local/default" ]]; then
        local f u md5_val base_url
        base_url="https://${domain_arg}:${port_arg}/s"
        while IFS= read -r f; do
            u=$(basename "${f}")
            md5_val=$(printf '%s\n' "${u}${salt_arg}" | md5sum | awk '{print $1}')
            if [[ "${SHOW_SECRETS}" == true ]]; then
                urls=$(jq \
                    --arg user "${u}" \
                    --arg default_url "${base_url}/default/${md5_val}" \
                    --arg clash_url "${base_url}/clashMetaProfiles/${md5_val}" \
                    --arg singbox_url "${base_url}/sing-box/${md5_val}" \
                    '. + [{user: $user, default: $default_url, clash: $clash_url, singbox: $singbox_url}]' <<<"${urls}")
            else
                urls=$(jq \
                    --arg user "${u}" \
                    '. + [{user: $user, default: "[REDACTED: pass --show-secrets to reveal]", clash: "[REDACTED]", singbox: "[REDACTED]"}]' <<<"${urls}")
            fi
        done < <(find "${V2RAY_AGENT_ROOT}/subscribe_local/default" -maxdepth 1 -type f | sort)
    fi

    json_ok "$(jq -n \
        --arg domain "${domain_arg}" \
        --argjson port "${port_arg}" \
        --arg conf "${sub_conf}" \
        --argjson secrets_redacted "$([[ "${SHOW_SECRETS}" == true ]] && echo false || echo true)" \
        --argjson subscriptions "${urls}" \
        '{dry_run: false, enabled: true, domain: $domain, port: $port, nginx_conf: $conf, secrets_redacted: $secrets_redacted, subscriptions: $subscriptions}')"
}

cmd_sub_disable() {
    CURRENT_CMD="sub.disable"
    while (($# > 0)); do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for sub disable: $1" ;;
        esac
    done

    local sub_conf="${V2RAY_AGENT_NGINX_CONF_DIR%/}/subscribe.conf"
    if [[ ! -f "${sub_conf}" ]]; then
        json_ok "$(jq -n --arg conf "${sub_conf}" '{dry_run: false, disabled: true, already_disabled: true, nginx_conf: $conf}')"
        return 0
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n --arg conf "${sub_conf}" '{dry_run: true, action: "would_disable_subscribe", nginx_conf: $conf}')"
        return 0
    fi

    rm -f "${sub_conf}"
    if command -v nginx >/dev/null 2>&1 && run_lib_quiet nginx -t; then
        run_lib_quiet handleNginx stop || true
        run_lib_quiet handleNginx start || true
    fi

    json_ok "$(jq -n --arg conf "${sub_conf}" '{dry_run: false, disabled: true, already_disabled: false, nginx_conf: $conf}')"
}

cmd_sub_urls() {
    CURRENT_CMD="sub.urls"
    local user_filter=""

    while (($# > 0)); do
        case "$1" in
            --user) user_filter=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for sub urls: $1" ;;
        esac
    done

    readNginxSubscribe 2>/dev/null || true
    if [[ -z "${subscribePort:-}" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "Nginx subscription server is not enabled; run 'vasma-cli sub enable' first"
    fi

    local salt_file="${V2RAY_AGENT_ROOT}/subscribe_local/subscribeSalt"
    if [[ ! -s "${salt_file}" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "Subscription salt file not found at ${salt_file}; run 'vasma-cli sub enable' or 'sub publish'"
    fi
    local salt_val
    salt_val=$(tr -d '[:space:]' <"${salt_file}")

    local default_dir="${V2RAY_AGENT_ROOT}/subscribe_local/default"
    if [[ ! -d "${default_dir}" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No local subscriptions found at ${default_dir}"
    fi

    local -a users_list=()
    if [[ -n "${user_filter}" ]]; then
        [[ -f "${default_dir}/${user_filter}" ]] || json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "User '${user_filter}' not found"
        users_list=("${user_filter}")
    else
        local f
        while IFS= read -r f; do
            users_list+=("$(basename "${f}")")
        done < <(find "${default_dir}" -maxdepth 1 -type f | sort)
    fi

    ((${#users_list[@]} > 0)) || json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No user subscriptions found"

    local sub_domain="${subscribeDomain:-}"
    [[ -z "${sub_domain}" ]] && sub_domain=$(detect_primary_domain)
    local scheme="${subscribeType:-https}"
    local base_url="${scheme}://${sub_domain}:${subscribePort}/s"

    local urls='[]'
    local u md5_val
    for u in "${users_list[@]}"; do
        md5_val=$(printf '%s\n' "${u}${salt_val}" | md5sum | awk '{print $1}')
        if [[ "${SHOW_SECRETS}" == true ]]; then
            urls=$(jq \
                --arg user "${u}" \
                --arg default_url "${base_url}/default/${md5_val}" \
                --arg clash_url "${base_url}/clashMetaProfiles/${md5_val}" \
                --arg singbox_url "${base_url}/sing-box/${md5_val}" \
                '. + [{user: $user, default: $default_url, clash: $clash_url, singbox: $singbox_url}]' <<<"${urls}")
        else
            urls=$(jq \
                --arg user "${u}" \
                '. + [{user: $user, default: "[REDACTED: pass --show-secrets to reveal]", clash: "[REDACTED]", singbox: "[REDACTED]"}]' <<<"${urls}")
        fi
    done

    json_ok "$(jq -n \
        --arg domain "${sub_domain}" \
        --argjson port "${subscribePort}" \
        --arg scheme "${scheme}" \
        --argjson secrets_redacted "$([[ "${SHOW_SECRETS}" == true ]] && echo false || echo true)" \
        --argjson subscriptions "${urls}" \
        '{domain: $domain, port: $port, scheme: $scheme, secrets_redacted: $secrets_redacted, subscriptions: $subscriptions}')"
}

# ==============================================================================
# Subcommand: user (list | add | delete)
# ==============================================================================

cmd_user() {
    local action=${1:-}
    [[ -n "${action}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "user requires a subcommand: list | add | delete"
    shift
    case "${action}" in
        list) cmd_user_list "$@" ;;
        add) cmd_user_add "$@" ;;
        delete) cmd_user_delete "$@" ;;
        -h|--help) usage; exit 0 ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown user subcommand: ${action}" ;;
    esac
}

collect_users_detailed() {
    local seen=$'\n'
    local users='[]'
    local dir file record name key uid label
    for dir in "${CLI_XRAY_CONF_DIR}" "${CLI_SB_CONF_DIR}"; do
        [[ -n "${dir}" && -d "${dir}" ]] || continue
        while IFS= read -r -d '' file; do
            case "${seen}" in *$'\n'"${file}"$'\n'*) continue ;; esac
            seen+="${file}"$'\n'
            label=$(basename "${file}" .json)
            while IFS= read -r record; do
                name=$(jq -r '.email // .name // .username // empty' <<<"${record}")
                [[ -z "${name}" ]] && continue
                uid=$(jq -r '.id // .uuid // .auth // .password // empty' <<<"${record}")
                key=$(accountUserKey "${name}")
                local display_uid
                display_uid=$(mask_secret "${uid}")
                users=$(jq -c \
                    --arg key "${key}" \
                    --arg name "${name}" \
                    --arg proto "${label}" \
                    --arg uid "${display_uid}" \
                    '([.[] | select(.key == $key)][0] // {key: $key, uuid: $uid, names: [], protocols: []}) as $cur |
                     map(select(.key != $key)) + [($cur | .names += [$name] | .names |= unique | .protocols += [$proto] | .protocols |= unique)]' \
                    <<<"${users}")
            done < <(jq -c '[.inbounds[]? | (.settings.clients[]?, .settings.users[]?, .users[]?)] | .[]' "${file}" 2>/dev/null || true)
        done < <(find "${dir}" -maxdepth 1 -type f -name '*_inbounds.json' -print0 2>/dev/null)
    done
    jq -c 'sort_by(.key)' <<<"${users}"
}

resolve_user_uuid_raw() {
    local target_key=$1
    local dir file record name key uid
    for dir in "${CLI_XRAY_CONF_DIR}" "${CLI_SB_CONF_DIR}"; do
        [[ -n "${dir}" && -d "${dir}" ]] || continue
        while IFS= read -r -d '' file; do
            while IFS= read -r record; do
                name=$(jq -r '.email // .name // .username // empty' <<<"${record}")
                [[ -z "${name}" ]] && continue
                key=$(accountUserKey "${name}")
                if [[ "${key}" == "${target_key}" ]]; then
                    uid=$(jq -r '.id // .uuid // .auth // .password // empty' <<<"${record}")
                    if [[ -n "${uid}" ]]; then
                        printf '%s' "${uid}"
                        return 0
                    fi
                fi
            done < <(jq -c '[.inbounds[]? | (.settings.clients[]?, .settings.users[]?, .users[]?)] | .[]' "${file}" 2>/dev/null || true)
        done < <(find "${dir}" -maxdepth 1 -type f -name '*_inbounds.json' -print0 2>/dev/null)
    done
    return 1
}

cmd_user_list() {
    CURRENT_CMD="user.list"
    while (($# > 0)); do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for user list: $1" ;;
        esac
    done

    detect_install_state
    if [[ "${CLI_MAIN_CORE}" == "none" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No v2ray-agent installation detected under ${V2RAY_AGENT_ROOT}"
    fi

    local users_json
    users_json=$(collect_users_detailed)
    json_ok "$(jq -n \
        --argjson count "$(jq 'length' <<<"${users_json}")" \
        --argjson secrets_redacted "$([[ "${SHOW_SECRETS}" == true ]] && echo false || echo true)" \
        --argjson users "${users_json}" \
        '{count: $count, secrets_redacted: $secrets_redacted, users: $users}')"
}

cmd_user_add() {
    CURRENT_CMD="user.add"
    local username="" uuid_arg="" do_publish=false

    while (($# > 0)); do
        case "$1" in
            --name) username=${2:-}; shift 2 ;;
            --uuid) uuid_arg=${2:-}; shift 2 ;;
            --publish) do_publish=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for user add: $1" ;;
        esac
    done

    [[ -n "${username}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "--name is required"
    if [[ ! "${username}" =~ ^[A-Za-z0-9._]+$ ]]; then
        json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --name '${username}' (use alphanumerics, dots, or underscores; avoid '-' and '/')"
    fi

    if [[ -z "${uuid_arg}" ]]; then
        if [[ -r /proc/sys/kernel/random/uuid ]]; then
            uuid_arg=$(cat /proc/sys/kernel/random/uuid)
        elif command -v uuidgen >/dev/null 2>&1; then
            uuid_arg=$(uuidgen | tr '[:upper:]' '[:lower:]')
        else
            json_err "${EXIT_RUNTIME}" "ERR_UUID_GEN" "Cannot generate UUID; pass --uuid explicitly"
        fi
    elif [[ ! "${uuid_arg}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid UUID format: ${uuid_arg}"
    fi

    detect_install_state
    if [[ "${CLI_MAIN_CORE}" == "none" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No v2ray-agent installation detected under ${V2RAY_AGENT_ROOT}"
    fi

    local -a files=()
    local f
    while IFS= read -r f; do files+=("${f}"); done < <(accountInboundFiles)
    ((${#files[@]} > 0)) || json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No inbound files found"

    # Check duplicate username or UUID
    if ! jq -es --arg id "${uuid_arg}" --arg key "$(accountUserKey "${username}")" '
      all(.[] | .inbounds[]? | (.settings.clients[]?,.settings.users[]?,.users[]?);
        (.id!=$id and .uuid!=$id and .auth!=$id and .password!=$id) and
        ((.email // .name // .username // "") | split("-")[0] != $key))' "${files[@]}" >/dev/null; then
        json_err "${EXIT_ARGS}" "ERR_ALREADY_EXISTS" "User '${username}' or UUID already exists"
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n \
            --arg name "${username}" \
            --arg uuid "$(mask_secret "${uuid_arg}")" \
            --argjson files_count "${#files[@]}" \
            '{dry_run: true, action: "would_add_user", user: $name, uuid: $uuid, inbound_files_count: $files_count}')"
        return 0
    fi

    local work index=0
    work=$(mktemp -d "${TMPDIR:-/tmp}/vasma-cli-add.XXXXXX")
    for f in "${files[@]}"; do
        cp -p "${f}" "${work}/${index}.backup"
        stageAccountAddition "${f}" "${uuid_arg}" "${username}" "${f}" >"${work}/${index}.json" || {
            rm -rf "${work}"
            json_err "${EXIT_RUNTIME}" "ERR_STAGE_FAILED" "Failed to stage user addition for ${f}"
        }
        index=$((index + 1))
    done

    if ! run_lib_quiet publishAccountFiles "${work}" "${files[@]}"; then
        json_err "${EXIT_RUNTIME}" "ERR_PUBLISH_ACCOUNT" "Failed to validate/apply user addition (rolled back)"
    fi

    local published=false
    if [[ "${do_publish}" == true ]]; then
        publish_subscriptions_internal || json_err "${EXIT_RUNTIME}" "ERR_PUBLISH_FAILED" "User added, but subscription republish failed"
        published=true
    fi

    json_ok "$(jq -n \
        --arg name "${username}" \
        --arg uuid "$(mask_secret "${uuid_arg}")" \
        --argjson published "${published}" \
        '{dry_run: false, action: "added", user: $name, uuid: $uuid, published: $published}')"
}

cmd_user_delete() {
    CURRENT_CMD="user.delete"
    local username="" uuid_arg="" do_publish=false

    while (($# > 0)); do
        case "$1" in
            --name) username=${2:-}; shift 2 ;;
            --uuid) uuid_arg=${2:-}; shift 2 ;;
            --publish) do_publish=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for user delete: $1" ;;
        esac
    done

    if [[ -n "${username}" && -n "${uuid_arg}" ]] || [[ -z "${username}" && -z "${uuid_arg}" ]]; then
        json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Provide exactly one of --name or --uuid"
    fi

    detect_install_state
    if [[ "${CLI_MAIN_CORE}" == "none" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "No v2ray-agent installation detected under ${V2RAY_AGENT_ROOT}"
    fi

    if [[ -n "${username}" ]]; then
        if ! uuid_arg=$(resolve_user_uuid_raw "${username}"); then
            json_err "${EXIT_NOT_FOUND}" "ERR_NOT_FOUND" "User '${username}' not found"
        fi
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n \
            --arg name "${username}" \
            --arg uuid "$(mask_secret "${uuid_arg}")" \
            '{dry_run: true, action: "would_delete_user", user: (if $name == "" then null else $name end), uuid: $uuid}')"
        return 0
    fi

    if ! run_lib_quiet deleteManagedAccount "${uuid_arg}"; then
        json_err "${EXIT_RUNTIME}" "ERR_DELETE_ACCOUNT" "Failed to delete user (rolled back)"
    fi

    local published=false
    if [[ "${do_publish}" == true ]]; then
        publish_subscriptions_internal || json_err "${EXIT_RUNTIME}" "ERR_PUBLISH_FAILED" "User deleted, but subscription republish failed"
        published=true
    fi

    json_ok "$(jq -n \
        --arg name "${username}" \
        --arg uuid "$(mask_secret "${uuid_arg}")" \
        --argjson published "${published}" \
        '{dry_run: false, action: "deleted", user: (if $name == "" then null else $name end), uuid: $uuid, published: $published}')"
}

# ==============================================================================
# Subcommand: cert (status | renew)
# ==============================================================================

cmd_cert() {
    local action=${1:-}
    [[ -n "${action}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "cert requires a subcommand: status | issue | renew"
    shift
    case "${action}" in
        status) cmd_cert_status "$@" ;;
        issue) cmd_cert_issue "$@" ;;
        renew) cmd_cert_renew "$@" ;;
        -h|--help) usage; exit 0 ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown cert subcommand: ${action}" ;;
    esac
}

ensure_acme_installed() {
    local email=$1
    local acme_bin="${V2RAY_AGENT_ACME_DIR}/acme.sh"
    if [[ -x "${acme_bin}" ]]; then
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        return 1
    fi
    local tmp_script
    tmp_script=$(mktemp "${TMPDIR:-/tmp}/get-acme.XXXXXX") || return 1
    if ! curl -fsSL https://get.acme.sh -o "${tmp_script}" 2>/dev/null; then
        rm -f "${tmp_script}"
        return 1
    fi
    local rc=0
    run_lib_quiet sh "${tmp_script}" "email=${email}" || rc=$?
    rm -f "${tmp_script}"
    [[ "${rc}" -eq 0 && -x "${acme_bin}" ]]
}

issue_cert_internal() {
    local target_domain=$1 dns_provider=$2 ca=$3 email=$4 force=$5
    local tls_dir="${V2RAY_AGENT_ROOT}/tls"
    mkdir -p "${tls_dir}"

    if [[ "${dns_provider}" != "cf" ]]; then
        return 2
    fi
    if [[ -z "${CF_Token:-}" ]]; then
        return 3
    fi

    ensure_acme_installed "${email}" || return 4

    local acme_bin="${V2RAY_AGENT_ACME_DIR}/acme.sh"
    run_lib_quiet "${acme_bin}" --set-default-ca --server "${ca}" --home "${V2RAY_AGENT_ACME_DIR}" || return 5

    local -a issue_cmd=(
        "${acme_bin}" --issue --dns dns_cf
        -d "${target_domain}"
        --keylength ec-384
        --home "${V2RAY_AGENT_ACME_DIR}"
    )
    [[ "${force}" == true ]] && issue_cmd+=(--force)

    local issue_rc=0
    run_lib_quiet "${issue_cmd[@]}" || issue_rc=$?
    # acme.sh returns 2 when cert is already valid and skipped
    if [[ "${issue_rc}" -ne 0 && "${issue_rc}" -ne 2 ]]; then
        return 5
    fi

    run_lib_quiet "${acme_bin}" --install-cert -d "${target_domain}" --ecc \
        --home "${V2RAY_AGENT_ACME_DIR}" \
        --fullchain-file "${tls_dir}/${target_domain}.crt" \
        --key-file "${tls_dir}/${target_domain}.key" || return 6

    chmod 600 "${tls_dir}/${target_domain}.key" 2>/dev/null || true
    printf '%s\n' "${target_domain}" >"${tls_dir}/domain"
    return 0
}

cmd_cert_issue() {
    CURRENT_CMD="cert.issue"
    local domain_arg="" dns_provider="cf" ca="letsencrypt" email="" force=false

    while (($# > 0)); do
        case "$1" in
            --domain) domain_arg=${2:-}; shift 2 ;;
            --dns) dns_provider=${2:-}; shift 2 ;;
            --ca) ca=${2:-}; shift 2 ;;
            --email) email=${2:-}; shift 2 ;;
            --force) force=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for cert issue: $1" ;;
        esac
    done

    [[ -n "${domain_arg}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "--domain is required"
    case "${dns_provider}" in
        cf) ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unsupported --dns provider: ${dns_provider} (currently supported: cf)" ;;
    esac
    case "${ca}" in
        letsencrypt|zerossl) ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unsupported --ca: ${ca} (expected letsencrypt|zerossl)" ;;
    esac
    [[ -z "${email}" ]] && email="acme@${domain_arg}"

    local existing
    existing=$(build_cert_status_json "${domain_arg}")
    if [[ "$(jq -r '.found' <<<"${existing}")" == "true" && "$(jq -r '.expired' <<<"${existing}")" == "false" && "$(jq -r '.needs_renewal' <<<"${existing}")" == "false" && "${force}" == false ]]; then
        json_ok "$(jq -n --argjson cert "${existing}" '{issued: false, reason: "already_valid", cert: $cert}')"
        return 0
    fi

    if [[ -z "${CF_Token:-}" ]]; then
        json_err "${EXIT_PREFLIGHT}" "ERR_MISSING_CREDENTIAL" "CF_Token environment variable is required for --dns cf (source /root/.cf_token before running)"
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n \
            --arg domain "${domain_arg}" \
            --arg dns "${dns_provider}" \
            --arg ca "${ca}" \
            --argjson force "${force}" \
            '{dry_run: true, action: "would_issue_cert", domain: $domain, dns: $dns, ca: $ca, keylength: "ec-384", force: $force}')"
        return 0
    fi

    local rc=0
    issue_cert_internal "${domain_arg}" "${dns_provider}" "${ca}" "${email}" "${force}" || rc=$?
    case "${rc}" in
        0) ;;
        3) json_err "${EXIT_PREFLIGHT}" "ERR_MISSING_CREDENTIAL" "CF_Token environment variable is required" ;;
        4) json_err "${EXIT_RUNTIME}" "ERR_ACME_INSTALL" "Failed to install acme.sh" ;;
        5) json_err "${EXIT_RUNTIME}" "ERR_CERT_ISSUE" "acme.sh failed to issue certificate for ${domain_arg}" ;;
        6) json_err "${EXIT_RUNTIME}" "ERR_CERT_INSTALL" "Certificate issued but failed to install into ${V2RAY_AGENT_ROOT}/tls/" ;;
        *) json_err "${EXIT_RUNTIME}" "ERR_CERT_ISSUE" "Unexpected error (${rc}) issuing certificate" ;;
    esac

    local after
    after=$(build_cert_status_json "${domain_arg}")
    json_ok "$(jq -n --argjson cert "${after}" '{issued: true, cert: $cert}')"
}

cmd_cert_status() {
    CURRENT_CMD="cert.status"
    local domain_arg=""
    while (($# > 0)); do
        case "$1" in
            --domain) domain_arg=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for cert status: $1" ;;
        esac
    done

    local data
    data=$(build_cert_status_json "${domain_arg}")
    if [[ "$(jq -r '.found' <<<"${data}")" != "true" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_CERT_NOT_FOUND" "TLS certificate not found" "${data}"
    fi
    json_ok "${data}"
}

cmd_cert_renew() {
    CURRENT_CMD="cert.renew"
    local domain_arg="" force=false
    while (($# > 0)); do
        case "$1" in
            --domain) domain_arg=${2:-}; shift 2 ;;
            --force) force=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for cert renew: $1" ;;
        esac
    done

    local before
    before=$(build_cert_status_json "${domain_arg}")
    if [[ "$(jq -r '.found' <<<"${before}")" != "true" ]]; then
        json_err "${EXIT_NOT_FOUND}" "ERR_CERT_NOT_FOUND" "TLS certificate not found" "${before}"
    fi

    local source_type needs_renewal target_domain acme_domain
    source_type=$(jq -r '.source' <<<"${before}")
    needs_renewal=$(jq -r '.needs_renewal' <<<"${before}")
    target_domain=$(jq -r '.domain' <<<"${before}")
    acme_domain=$(jq -r '.acme_domain' <<<"${before}")

    if [[ "${source_type}" == "custom" ]]; then
        json_err "${EXIT_PREFLIGHT}" "ERR_CUSTOM_CERT" "Custom certificate detected; acme.sh renewal is not applicable" "${before}"
    fi

    if [[ "${needs_renewal}" != "true" && "${force}" == false ]]; then
        json_ok "$(jq -n --argjson before "${before}" \
            '{renewed: false, reason: "still_valid", cert: $before}')"
        return 0
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n --argjson before "${before}" --argjson force "${force}" \
            '{dry_run: true, action: "would_renew_cert", force: $force, cert: $before}')"
        return 0
    fi

    local acme_bin="${V2RAY_AGENT_ACME_DIR}/acme.sh"
    [[ -x "${acme_bin}" ]] || json_err "${EXIT_PREFLIGHT}" "ERR_MISSING_ACME" "acme.sh not found at ${acme_bin}"

    local -a renew_cmd=("${acme_bin}" --renew -d "${acme_domain}" --ecc --home "${V2RAY_AGENT_ACME_DIR}")
    [[ "${force}" == true ]] && renew_cmd+=(--force)

    if ! run_lib_quiet "${renew_cmd[@]}"; then
        json_err "${EXIT_RUNTIME}" "ERR_RENEW_FAILED" "acme.sh renewal failed for ${acme_domain}"
    fi

    if ! run_lib_quiet "${acme_bin}" --install-cert -d "${acme_domain}" --ecc \
        --home "${V2RAY_AGENT_ACME_DIR}" \
        --fullchain-file "${V2RAY_AGENT_ROOT}/tls/${target_domain}.crt" \
        --key-file "${V2RAY_AGENT_ROOT}/tls/${target_domain}.key"; then
        json_err "${EXIT_RUNTIME}" "ERR_INSTALL_CERT_FAILED" "Certificate renewed but install-cert failed"
    fi

    local after
    after=$(build_cert_status_json "${target_domain}")
    json_ok "$(jq -n --argjson before "${before}" --argjson after "${after}" \
        '{renewed: true, before: $before, after: $after}')"
}

# ==============================================================================
# Subcommand: install (Phase 2: unattended xhttp_tls / reality_vision / tuic)
# ==============================================================================

generate_random_hex() {
    local bytes=${1:-4}
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "${bytes}"
    else
        tr -dc 'a-f0-9' </dev/urandom | head -c "$((bytes * 2))"
    fi
}

generate_uuid_value() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    elif command -v uuidgen >/dev/null 2>&1; then
        uuidgen | tr '[:upper:]' '[:lower:]'
    elif [[ -x "${V2RAY_AGENT_ROOT}/sing-box/sing-box" ]]; then
        "${V2RAY_AGENT_ROOT}/sing-box/sing-box" generate uuid
    elif [[ -x "${V2RAY_AGENT_ROOT}/xray/xray" ]]; then
        "${V2RAY_AGENT_ROOT}/xray/xray" uuid
    else
        return 1
    fi
}

cmd_install() {
    CURRENT_CMD="install"
    local protocols_arg="" domain_arg="" username="main" uuid_arg=""
    local xhttp_port="11451" xhttp_path="" xhttp_alpn="h2" xhttp_mode="direct"
    local adv_address="" adv_port=""
    local reality_port="11452" reality_sni="www.microsoft.com" reality_target_port="443"
    local reality_self_fallback=false reality_fallback_port="31310"
    local tuic_port="11465" tuic_cc="bbr"
    local anytls_port="11453"
    local ws_port="11454" ws_path=""
    local hy2_port="11466" hy2_up="100" hy2_down="100"
    local dns_provider="" skip_cert=false

    while (($# > 0)); do
        case "$1" in
            --protocols) protocols_arg=${2:-}; shift 2 ;;
            --domain) domain_arg=${2:-}; shift 2 ;;
            --user) username=${2:-}; shift 2 ;;
            --uuid) uuid_arg=${2:-}; shift 2 ;;
            --xhttp-port) xhttp_port=${2:-}; shift 2 ;;
            --xhttp-path) xhttp_path=${2:-}; shift 2 ;;
            --xhttp-alpn) xhttp_alpn=${2:-}; shift 2 ;;
            --xhttp-mode) xhttp_mode=${2:-}; shift 2 ;;
            --advertise-address) adv_address=${2:-}; shift 2 ;;
            --advertise-port) adv_port=${2:-}; shift 2 ;;
            --reality-port) reality_port=${2:-}; shift 2 ;;
            --reality-sni) reality_sni=${2:-}; shift 2 ;;
            --reality-target-port) reality_target_port=${2:-}; shift 2 ;;
            --reality-self-fallback) reality_self_fallback=true; shift ;;
            --reality-fallback-port) reality_fallback_port=${2:-}; shift 2 ;;
            --tuic-port) tuic_port=${2:-}; shift 2 ;;
            --tuic-cc) tuic_cc=${2:-}; shift 2 ;;
            --anytls-port) anytls_port=${2:-}; shift 2 ;;
            --ws-port) ws_port=${2:-}; shift 2 ;;
            --ws-path) ws_path=${2:-}; shift 2 ;;
            --hy2-port) hy2_port=${2:-}; shift 2 ;;
            --hy2-up) hy2_up=${2:-}; shift 2 ;;
            --hy2-down) hy2_down=${2:-}; shift 2 ;;
            --dns) dns_provider=${2:-}; shift 2 ;;
            --skip-cert) skip_cert=true; shift ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for install: $1" ;;
        esac
    done

    [[ -n "${protocols_arg}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "--protocols is required (comma-separated: xhttp_tls,reality_vision,tuic,anytls,vless_ws,hysteria2)"
    if [[ ! "${username}" =~ ^[A-Za-z0-9._]+$ ]]; then
        json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --user '${username}'"
    fi

    local want_xhttp=false want_reality=false want_tuic=false want_anytls=false want_ws=false want_hy2=false
    local IFS=','
    local p
    for p in ${protocols_arg}; do
        p=$(printf '%s' "${p}" | tr -d '[:space:]')
        case "${p}" in
            xhttp_tls|xhttp-tls) want_xhttp=true ;;
            reality_vision|reality-vision) want_reality=true ;;
            tuic) want_tuic=true ;;
            anytls) want_anytls=true ;;
            vless_ws|vless-ws|ws) want_ws=true ;;
            hysteria2|hy2) want_hy2=true ;;
            "") ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unsupported protocol: ${p} (expected xhttp_tls, reality_vision, tuic, anytls, vless_ws, hysteria2)" ;;
        esac
    done
    unset IFS

    if [[ "${want_xhttp}" == false && "${want_reality}" == false && "${want_tuic}" == false && "${want_anytls}" == false && "${want_ws}" == false && "${want_hy2}" == false ]]; then
        json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "At least one valid protocol must be selected"
    fi

    local needs_tls=false
    if [[ "${want_xhttp}" == true || "${want_tuic}" == true || "${want_anytls}" == true || "${want_ws}" == true || "${want_hy2}" == true || ( "${want_reality}" == true && "${reality_self_fallback}" == true ) ]]; then
        needs_tls=true
        [[ -n "${domain_arg}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "--domain is required when installing TLS-based protocols or --reality-self-fallback"
    fi

    local reality_target_host="${reality_sni}"
    if [[ "${want_reality}" == true && "${reality_self_fallback}" == true ]]; then
        isValidXHTTPTLSPort "${reality_fallback_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --reality-fallback-port: ${reality_fallback_port}"
        reality_sni="${domain_arg}"
        reality_target_host="127.0.0.1"
        reality_target_port="${reality_fallback_port}"
    fi

    local xhttp_eff_path="" ws_eff_path=""
    if [[ "${want_xhttp}" == true ]]; then
        isValidXHTTPTLSPort "${xhttp_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --xhttp-port: ${xhttp_port}"
        case "${xhttp_alpn}" in
            h2|h3|h2,h3) ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --xhttp-alpn: ${xhttp_alpn}" ;;
        esac
        case "${xhttp_mode}" in
            direct|tunnel) ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --xhttp-mode: ${xhttp_mode}" ;;
        esac
        [[ -z "${adv_address}" ]] && adv_address="${domain_arg}"
        [[ -z "${adv_port}" ]] && adv_port="${xhttp_port}"
        isValidXHTTPTLSPort "${adv_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --advertise-port: ${adv_port}"
        if [[ -z "${xhttp_path}" ]]; then
            local existing_xhttp_path
            existing_xhttp_path=$(get_effective_xhttp_path)
            if [[ -n "${existing_xhttp_path}" ]]; then
                xhttp_eff_path="${existing_xhttp_path}"
            else
                xhttp_eff_path="/$(generate_random_hex 4)xHTTP"
            fi
        elif [[ "${xhttp_path}" == /* ]]; then
            xhttp_eff_path="${xhttp_path}"
        else
            xhttp_eff_path="/${xhttp_path%xHTTP}xHTTP"
        fi
    fi
    if [[ "${want_reality}" == true ]]; then
        isValidXHTTPTLSPort "${reality_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --reality-port: ${reality_port}"
        isValidXHTTPTLSPort "${reality_target_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --reality-target-port: ${reality_target_port}"
    fi
    if [[ "${want_tuic}" == true ]]; then
        isValidXHTTPTLSPort "${tuic_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --tuic-port: ${tuic_port}"
        case "${tuic_cc}" in
            bbr|cubic|new_reno) ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --tuic-cc: ${tuic_cc}" ;;
        esac
    fi
    if [[ "${want_anytls}" == true ]]; then
        isValidXHTTPTLSPort "${anytls_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --anytls-port: ${anytls_port}"
    fi
    if [[ "${want_ws}" == true ]]; then
        isValidXHTTPTLSPort "${ws_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --ws-port: ${ws_port}"
        if [[ -z "${ws_path}" ]]; then
            if [[ -n "${xhttp_eff_path}" && "${xhttp_eff_path}" == /*xHTTP ]]; then
                local base_p="${xhttp_eff_path#/}"
                ws_eff_path="/${base_p%xHTTP}ws"
            else
                ws_eff_path="/$(generate_random_hex 4)ws"
            fi
        elif [[ "${ws_path}" == /* ]]; then
            ws_eff_path="${ws_path}"
        else
            ws_eff_path="/${ws_path%ws}ws"
        fi
    fi
    if [[ "${want_hy2}" == true ]]; then
        isValidXHTTPTLSPort "${hy2_port}" || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --hy2-port: ${hy2_port}"
        [[ "${hy2_up}" =~ ^[1-9][0-9]*$ ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --hy2-up: ${hy2_up}"
        [[ "${hy2_down}" =~ ^[1-9][0-9]*$ ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --hy2-down: ${hy2_down}"
    fi

    if [[ -z "${uuid_arg}" ]]; then
        uuid_arg=$(generate_uuid_value) || json_err "${EXIT_RUNTIME}" "ERR_UUID_GEN" "Failed to generate UUID"
    elif [[ ! "${uuid_arg}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --uuid: ${uuid_arg}"
    fi

    # Core selection:
    #   - If any sing-box protocol (tuic, anytls, vless_ws, hysteria2) is selected:
    #     sing-box is main core (also handles optional Reality+Vision),
    #     and Xray runs standalone if XHTTP+TLS is also selected (coexistence).
    #   - Otherwise: Xray is main core (handles XHTTP+TLS + optional Reality+Vision).
    local need_sb=false need_xray=false main_core="xray" coexistence=false reality_core="xray"
    if [[ "${want_tuic}" == true || "${want_anytls}" == true || "${want_ws}" == true || "${want_hy2}" == true ]]; then
        need_sb=true
        main_core="sing-box"
        reality_core="sing-box"
        if [[ "${want_xhttp}" == true ]]; then
            need_xray=true
            coexistence=true
        fi
    else
        need_xray=true
        main_core="xray"
        reality_core="xray"
    fi

    local plan_json
    plan_json=$(jq -n \
        --arg main_core "${main_core}" \
        --argjson coexistence "${coexistence}" \
        --arg domain "${domain_arg}" \
        --arg user "${username}" \
        --arg uuid "$(mask_secret "${uuid_arg}")" \
        --argjson want_xhttp "${want_xhttp}" \
        --argjson xhttp_port "${xhttp_port}" \
        --arg xhttp_eff_path "${xhttp_eff_path}" \
        --arg xhttp_alpn "${xhttp_alpn}" \
        --arg xhttp_mode "${xhttp_mode}" \
        --arg adv_address "${adv_address}" \
        --argjson adv_port "${adv_port:-0}" \
        --argjson want_reality "${want_reality}" \
        --arg reality_core "${reality_core}" \
        --argjson reality_port "${reality_port}" \
        --arg reality_sni "${reality_sni}" \
        --arg reality_target "${reality_target_host}:${reality_target_port}" \
        --argjson reality_self_fallback "${reality_self_fallback}" \
        --argjson want_tuic "${want_tuic}" \
        --argjson tuic_port "${tuic_port}" \
        --arg tuic_cc "${tuic_cc}" \
        --argjson want_anytls "${want_anytls}" \
        --argjson anytls_port "${anytls_port}" \
        --argjson want_ws "${want_ws}" \
        --argjson ws_port "${ws_port}" \
        --arg ws_eff_path "${ws_eff_path}" \
        --argjson want_hy2 "${want_hy2}" \
        --argjson hy2_port "${hy2_port}" \
        --argjson hy2_up "${hy2_up}" \
        --argjson hy2_down "${hy2_down}" \
        '{
            main_core: $main_core,
            coexistence: $coexistence,
            domain: (if $domain == "" then null else $domain end),
            user: $user,
            uuid: $uuid,
            protocols: {
                xhttp_tls: (if $want_xhttp then {enabled: true, core: "xray", entry_mode: $xhttp_mode, listen_port: $xhttp_port, advertise_address: $adv_address, advertise_port: $adv_port, alpn: $xhttp_alpn, effective_path: $xhttp_eff_path} else {enabled: false} end),
                reality_vision: (if $want_reality then {enabled: true, core: $reality_core, listen_port: $reality_port, sni: $reality_sni, target: $reality_target, self_fallback: $reality_self_fallback} else {enabled: false} end),
                tuic: (if $want_tuic then {enabled: true, core: "sing-box", listen_port: $tuic_port, congestion_control: $tuic_cc} else {enabled: false} end),
                anytls: (if $want_anytls then {enabled: true, core: "sing-box", listen_port: $anytls_port} else {enabled: false} end),
                vless_ws: (if $want_ws then {enabled: true, core: "sing-box", listen_port: $ws_port, effective_path: $ws_eff_path} else {enabled: false} end),
                hysteria2: (if $want_hy2 then {enabled: true, core: "sing-box", listen_port: $hy2_port, up_mbps: $hy2_up, down_mbps: $hy2_down} else {enabled: false} end)
            }
        }')

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n --argjson plan "${plan_json}" '{dry_run: true, action: "would_install", plan: $plan}')"
        return 0
    fi

    if [[ "$(id -u)" -ne 0 ]]; then
        json_err "${EXIT_PREFLIGHT}" "ERR_NOT_ROOT" "install requires root privileges"
    fi

    # 1. Prepare directories and detect CPU vendor
    run_lib_quiet mkdirTools
    run_lib_quiet checkCPUVendor
    if [[ "${release}" == "alpine" ]]; then
        # Ensure basic packages for binaries/certs exist on Alpine
        if ! command -v unzip >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1 || ! command -v socat >/dev/null 2>&1; then
            run_lib_quiet apk add --no-cache unzip tar socat ca-certificates || true
        fi
    fi

    # 2. Ensure TLS certificate if required
    local cert_json=null
    if [[ "${needs_tls}" == true && "${skip_cert}" == false ]]; then
        cert_json=$(build_cert_status_json "${domain_arg}")
        if [[ "$(jq -r '.found' <<<"${cert_json}")" != "true" || "$(jq -r '.expired' <<<"${cert_json}")" == "true" ]]; then
            if [[ "${dns_provider}" == "cf" ]]; then
                local cert_rc=0
                issue_cert_internal "${domain_arg}" "cf" "letsencrypt" "acme@${domain_arg}" false || cert_rc=$?
                if [[ "${cert_rc}" -ne 0 ]]; then
                    json_err "${EXIT_RUNTIME}" "ERR_CERT_ISSUE" "Failed to issue TLS certificate via Cloudflare DNS API (rc=${cert_rc})"
                fi
                cert_json=$(build_cert_status_json "${domain_arg}")
            else
                json_err "${EXIT_PREFLIGHT}" "ERR_CERT_REQUIRED" "TLS certificate for ${domain_arg} not found; pass --dns cf (with CF_Token env) or run 'cli.sh cert issue' first"
            fi
        fi
    fi

    # 2b. Set up local HTTPS static fallback site if --reality-self-fallback is enabled
    if [[ "${want_reality}" == true && "${reality_self_fallback}" == true ]]; then
        ensure_nginx_installed || json_err "${EXIT_RUNTIME}" "ERR_NGINX_INSTALL" "Failed to install nginx for --reality-self-fallback"
        local fb_conf_dir="${V2RAY_AGENT_NGINX_CONF_DIR%/}"
        local fb_conf="${fb_conf_dir}/reality_self_fallback.conf"
        mkdir -p "${fb_conf_dir}" /usr/share/nginx/html
        if [[ ! -s /usr/share/nginx/html/index.html ]]; then
            cat >/usr/share/nginx/html/index.html <<'EOF'
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Welcome</title></head><body><h1>Welcome</h1></body></html>
EOF
        fi
        local fb_listen
        fb_listen=$(write_nginx_http2_listen "127.0.0.1" "${reality_target_port}")
        cat >"${fb_conf}" <<EOF
server {
    ${fb_listen}
    server_name ${domain_arg};
    ssl_certificate ${V2RAY_AGENT_ROOT}/tls/${domain_arg}.crt;
    ssl_certificate_key ${V2RAY_AGENT_ROOT}/tls/${domain_arg}.key;
    ssl_protocols TLSv1.3;
    root /usr/share/nginx/html;
    index index.html;
}
EOF
        if ! run_lib_quiet nginx -t; then
            rm -f "${fb_conf}"
            json_err "${EXIT_RUNTIME}" "ERR_NGINX_CONFIG" "nginx -t failed for reality_self_fallback.conf; rolled back"
        fi
        run_lib_quiet bootStartup nginx || true
        run_lib_quiet handleNginx stop || true
        run_lib_quiet handleNginx start || json_err "${EXIT_RUNTIME}" "ERR_NGINX_START" "Failed to start nginx for --reality-self-fallback"
    fi

    # 3. Install core binaries (non-interactive)
    lastInstallationConfig=true
    if [[ "${need_sb}" == true ]]; then
        run_lib_quiet installSingBox 1 || json_err "${EXIT_RUNTIME}" "ERR_INSTALL_SINGBOX" "Failed to install sing-box"
    fi
    if [[ "${need_xray}" == true ]]; then
        run_lib_quiet installXray 1 || json_err "${EXIT_RUNTIME}" "ERR_INSTALL_XRAY" "Failed to install xray"
    fi

    # Prepare client record for initSingBoxClients / initXrayClients
    currentUUID="${uuid_arg}"
    currentClients=$(jq -cn --arg id "${uuid_arg}" --arg name "${username}" '[{id: $id, email: $name}]')
    domain="${domain_arg}"
    currentHost="${domain_arg}"

    # 4. Write sing-box configs if needed
    local reality_pub=""
    if [[ "${need_sb}" == true ]]; then
        local sb_dir="${V2RAY_AGENT_ROOT}/sing-box/conf/config"
        singBoxConfigPath="${sb_dir}/"
        mkdir -p "${sb_dir}"

        if [[ ! -f "${sb_dir}/00_log.json" ]]; then
            cat >"${sb_dir}/00_log.json" <<EOF
{
  "log": {
    "level": "warn",
    "output": "${V2RAY_AGENT_ROOT}/sing-box/error.log",
    "timestamp": true
  }
}
EOF
        fi
        if [[ ! -f "${sb_dir}/01_direct_outbound.json" ]]; then
            run_lib_quiet addSingBoxOutbound 01_direct_outbound || json_err "${EXIT_RUNTIME}" "ERR_SB_OUTBOUND" "Failed to write sing-box direct outbound"
        fi

        if [[ "${want_reality}" == true && "${reality_core}" == "sing-box" ]]; then
            local key_out priv_key pub_key
            key_out=$("${V2RAY_AGENT_ROOT}/sing-box/sing-box" generate reality-keypair) || json_err "${EXIT_RUNTIME}" "ERR_REALITY_KEY" "Failed to generate Reality keypair"
            priv_key=$(awk -F': ' '/PrivateKey/{print $2}' <<<"${key_out}" | tr -d '[:space:]')
            pub_key=$(awk -F': ' '/PublicKey/{print $2}' <<<"${key_out}" | tr -d '[:space:]')
            [[ -n "${priv_key}" && -n "${pub_key}" ]] || json_err "${EXIT_RUNTIME}" "ERR_REALITY_KEY" "Failed to parse Reality keypair"
            reality_pub="${pub_key}"
            printf 'privateKey:%s\npublicKey:%s\n' "${priv_key}" "${pub_key}" >"${sb_dir}/reality_key"
            chmod 600 "${sb_dir}/reality_key"

            local sb_rv_users
            sb_rv_users=$(initSingBoxClients 7)
            cat >"${sb_dir}/07_VLESS_vision_reality_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "type": "vless",
      "listen": "::",
      "listen_port": ${reality_port},
      "tag": "VLESSReality",
      "users": ${sb_rv_users},
      "tls": {
        "enabled": true,
        "server_name": "${reality_sni}",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "${reality_target_host}",
            "server_port": ${reality_target_port}
          },
          "private_key": "${priv_key}",
          "short_id": [
            "",
            "6ba85179e30d4fc2"
          ]
        }
      }
    }
  ]
}
EOF
        fi

        if [[ "${want_tuic}" == true ]]; then
            local sb_tuic_users
            sb_tuic_users=$(initSingBoxClients 9)
            cat >"${sb_dir}/09_tuic_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "type": "tuic",
      "listen": "::",
      "tag": "singbox-tuic-in",
      "listen_port": ${tuic_port},
      "users": ${sb_tuic_users},
      "congestion_control": "${tuic_cc}",
      "tls": {
        "enabled": true,
        "server_name": "${domain_arg}",
        "alpn": [
          "h3"
        ],
        "certificate_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.crt",
        "key_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.key"
      }
    }
  ]
}
EOF
        fi

        if [[ "${want_anytls}" == true ]]; then
            local sb_anytls_users
            sb_anytls_users=$(initSingBoxClients 13)
            cat >"${sb_dir}/13_anytls_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "type": "anytls",
      "listen": "::",
      "tag": "anytls",
      "listen_port": ${anytls_port},
      "users": ${sb_anytls_users},
      "tls": {
        "enabled": true,
        "server_name": "${domain_arg}",
        "certificate_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.crt",
        "key_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.key"
      }
    }
  ]
}
EOF
        fi

        if [[ "${want_ws}" == true ]]; then
            local sb_ws_users
            sb_ws_users=$(initSingBoxClients 1)
            cat >"${sb_dir}/03_VLESS_WS_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "type": "vless",
      "listen": "::",
      "listen_port": ${ws_port},
      "tag": "VLESSWS",
      "users": ${sb_ws_users},
      "tls": {
        "server_name": "${domain_arg}",
        "enabled": true,
        "certificate_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.crt",
        "key_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.key"
      },
      "transport": {
        "type": "ws",
        "path": "${ws_eff_path}",
        "max_early_data": 2048,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    }
  ]
}
EOF
        fi

        if [[ "${want_hy2}" == true ]]; then
            local sb_hy2_users
            sb_hy2_users=$(initSingBoxClients 6)
            cat >"${sb_dir}/06_hysteria2_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "listen": "::",
      "listen_port": ${hy2_port},
      "users": ${sb_hy2_users},
      "up_mbps": ${hy2_down},
      "down_mbps": ${hy2_up},
      "tls": {
        "enabled": true,
        "server_name": "${domain_arg}",
        "alpn": [
          "h3"
        ],
        "certificate_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.crt",
        "key_path": "${V2RAY_AGENT_ROOT}/tls/${domain_arg}.key"
      }
    }
  ]
}
EOF
        fi

        run_lib_quiet setSniffRouting || true
        run_lib_quiet singBoxMergeConfig || json_err "${EXIT_RUNTIME}" "ERR_SB_CONFIG" "sing-box config merge/check failed"
        run_lib_quiet installSingBoxService 1 || json_err "${EXIT_RUNTIME}" "ERR_SB_SERVICE" "Failed to register sing-box service"
        run_lib_quiet handleSingBox stop transaction || true
        run_lib_quiet handleSingBox start transaction || json_err "${EXIT_RUNTIME}" "ERR_SB_START" "Failed to start sing-box service"
    fi

    # 5. Write Xray configs if needed
    if [[ "${need_xray}" == true ]]; then
        local xr_dir="${V2RAY_AGENT_ROOT}/xray/conf"
        xrayConfigPath="${xr_dir}/"
        configPath="${xr_dir}/"
        mkdir -p "${xr_dir}"

        if [[ ! -f "${xr_dir}/00_log.json" ]]; then
            cat >"${xr_dir}/00_log.json" <<EOF
{
  "log": {
    "error": "${V2RAY_AGENT_ROOT}/xray/error.log",
    "loglevel": "warning",
    "dnsLog": false
  }
}
EOF
        fi
        if [[ ! -f "${xr_dir}/12_policy.json" ]]; then
            cat >"${xr_dir}/12_policy.json" <<'EOF'
{
  "policy": {
    "levels": {
      "0": {
        "handshake": 4,
        "connIdle": 280
      }
    }
  }
}
EOF
        fi
        [[ -f "${xr_dir}/z_direct_outbound.json" ]] || run_lib_quiet addXrayOutbound "z_direct_outbound"
        [[ -f "${xr_dir}/09_routing.json" ]] || initXrayRoutingRules "${xr_dir}/09_routing.json"
        [[ -f "${xr_dir}/11_dns.json" ]] || printf '%s\n' '{"dns":{"servers":["localhost"]}}' >"${xr_dir}/11_dns.json"

        if [[ "${want_reality}" == true && "${reality_core}" == "xray" ]]; then
            local xr_key priv_key pub_key
            xr_key=$("${V2RAY_AGENT_ROOT}/xray/xray" x25519) || json_err "${EXIT_RUNTIME}" "ERR_REALITY_KEY" "Failed to generate Xray x25519 keypair"
            priv_key=$(awk -F': ' '/Private/{print $2}' <<<"${xr_key}" | tr -d '[:space:]')
            pub_key=$(awk -F': ' '/Public|Password/{print $2}' <<<"${xr_key}" | head -n 1 | tr -d '[:space:]')
            [[ -n "${priv_key}" && -n "${pub_key}" ]] || json_err "${EXIT_RUNTIME}" "ERR_REALITY_KEY" "Failed to parse Xray x25519 keypair"
            reality_pub="${pub_key}"

            local xr_rv_clients
            xr_rv_clients=$(initXrayClients 7)
            cat >"${xr_dir}/07_VLESS_vision_reality_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "port": ${reality_port},
      "protocol": "dokodemo-door",
      "tag": "VLESSRealityDoor",
      "settings": {
        "address": "127.0.0.1",
        "port": 31301,
        "network": "tcp"
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["tls"]
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 31301,
      "protocol": "vless",
      "tag": "VLESSReality",
      "settings": {
        "clients": ${xr_rv_clients},
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "${reality_target_host}:${reality_target_port}",
          "xver": 0,
          "serverNames": ["${reality_sni}"],
          "privateKey": "${priv_key}",
          "publicKey": "${pub_key}",
          "shortIds": ["", "6ba85179e30d4fc2"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ]
}
EOF
        fi

        if [[ "${want_xhttp}" == true ]]; then
            local xr_xhttp_clients
            xr_xhttp_clients=$(initXrayClients 14)
            buildXrayXHTTPTLSConfig "${xhttp_port}" "${domain_arg}" "${xhttp_eff_path}" "${xr_xhttp_clients}" "${xhttp_mode}" "${xhttp_alpn}" \
                >"${xr_dir}/14_VLESS_XHTTP_TLS_inbounds.json" || json_err "${EXIT_RUNTIME}" "ERR_XHTTP_CONFIG" "Failed to generate XHTTP TLS config"

            xhttpTLSEntryMode="${xhttp_mode}"
            xHTTPTLSPort="${xhttp_port}"
            xhttpTLSAdvertiseAddress="${adv_address}"
            xhttpTLSAdvertisePort="${adv_port}"
            xhttpTLSALPN="${xhttp_alpn}"
            writeXHTTPTLSEndpointSettings || json_err "${EXIT_RUNTIME}" "ERR_XHTTP_SETTINGS" "Failed to write xhttp_tls.json"
        fi

        run_lib_quiet "${V2RAY_AGENT_ROOT}/xray/xray" run -test -confdir "${xr_dir}" || json_err "${EXIT_RUNTIME}" "ERR_XRAY_CONFIG" "Xray config validation failed"
        run_lib_quiet installXrayService 1 || json_err "${EXIT_RUNTIME}" "ERR_XRAY_SERVICE" "Failed to register Xray service"
        run_lib_quiet handleXray stop transaction || true
        run_lib_quiet handleXray start transaction || json_err "${EXIT_RUNTIME}" "ERR_XRAY_START" "Failed to start Xray service"
    fi

    # 6. Generate local subscriptions & install vasma-cli / vasma shortcuts if writable
    publish_subscriptions_internal || log_err "Warning: local subscription generation returned non-zero"
    if [[ -w /usr/local/bin ]]; then
        ln -sf "${SCRIPT_DIR}/cli.sh" /usr/local/bin/vasma-cli 2>/dev/null || true
        [[ -f "${V2RAY_AGENT_INSTALL_SCRIPT}" ]] && ln -sf "${V2RAY_AGENT_INSTALL_SCRIPT}" /usr/local/bin/vasma 2>/dev/null || true
    fi

    local final_data
    final_data=$(jq -n \
        --argjson plan "${plan_json}" \
        --arg reality_pub "$(mask_secret "${reality_pub}")" \
        --argjson cert "${cert_json}" \
        --argjson xray_running "$(is_process_running "xray/xray")" \
        --argjson sb_running "$(is_process_running "sing-box/sing-box")" \
        '{
            dry_run: false,
            installed: true,
            plan: $plan,
            reality_public_key: (if $reality_pub == "" then null else $reality_pub end),
            cert: $cert,
            services: {
                xray_running: $xray_running,
                sing_box_running: $sb_running
            }
        }')
    json_ok "${final_data}"
}

# ==============================================================================
# Subcommand: self-install (create global vasma-cli symlink)
# ==============================================================================

cmd_self_install() {
    CURRENT_CMD="self-install"
    local bin_path="/usr/local/bin/vasma-cli"
    while (($# > 0)); do
        case "$1" in
            --bin) bin_path=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for self-install: $1" ;;
        esac
    done

    local target="${SCRIPT_DIR}/cli.sh"
    local bin_dir
    bin_dir=$(dirname "${bin_path}")
    local vasma_bin="${bin_dir}/vasma"
    local vasma_target="${V2RAY_AGENT_INSTALL_SCRIPT}"

    if [[ "${DRY_RUN}" == true ]]; then
        json_ok "$(jq -n \
            --arg bin "${bin_path}" \
            --arg target "${target}" \
            --arg vasma_bin "${vasma_bin}" \
            --arg vasma_target "${vasma_target}" \
            '{dry_run: true, action: "would_symlink", bin: $bin, target: $target, vasma_bin: $vasma_bin, vasma_target: $vasma_target}')"
        return 0
    fi

    mkdir -p "${bin_dir}" || json_err "${EXIT_PREFLIGHT}" "ERR_PERMISSION" "Cannot create directory for ${bin_path}"
    chmod +x "${target}" || true
    ln -sf "${target}" "${bin_path}" || json_err "${EXIT_RUNTIME}" "ERR_SYMLINK" "Failed to create symlink ${bin_path} -> ${target}"
    local vasma_installed=false
    if [[ -f "${vasma_target}" ]]; then
        chmod +x "${vasma_target}" || true
        if ln -sf "${vasma_target}" "${vasma_bin}"; then
            vasma_installed=true
        fi
    fi
    json_ok "$(jq -n \
        --arg bin "${bin_path}" \
        --arg target "${target}" \
        --arg vasma_bin "${vasma_bin}" \
        --arg vasma_target "${vasma_target}" \
        --argjson vasma_installed "${vasma_installed}" \
        '{dry_run: false, installed: true, bin: $bin, target: $target, vasma_installed: $vasma_installed, vasma_bin: (if $vasma_installed then $vasma_bin else null end), vasma_target: (if $vasma_installed then $vasma_target else null end)}')"
}

# ==============================================================================
# Subcommand: service (restart | reload | logs)
# ==============================================================================

cmd_service() {
    local action=${1:-}
    [[ -n "${action}" ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "service requires a subcommand: restart | reload | logs"
    shift
    case "${action}" in
        restart|reload) cmd_service_restart "${action}" "$@" ;;
        logs) cmd_service_logs "$@" ;;
        -h|--help) usage; exit 0 ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown service subcommand: ${action}" ;;
    esac
}

cmd_service_restart() {
    local action=$1
    shift
    CURRENT_CMD="service.${action}"
    local core="all"

    while (($# > 0)); do
        case "$1" in
            --core) core=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for service ${action}: $1" ;;
        esac
    done

    case "${core}" in
        xray|singbox|nginx|all) ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --core: ${core} (expected xray|singbox|nginx|all)" ;;
    esac

    detect_install_state
    local -a targets=()
    if [[ "${core}" == "all" ]]; then
        [[ -n "${CLI_XRAY_CONF_DIR}" ]] && targets+=("xray")
        [[ -n "${CLI_SB_CONF_DIR}" ]] && targets+=("singbox")
        command -v nginx >/dev/null 2>&1 && targets+=("nginx")
    else
        targets=("${core}")
    fi

    local results='[]'
    local t
    for t in "${targets[@]}"; do
        if [[ "${DRY_RUN}" == true ]]; then
            results=$(jq --arg svc "${t}" '. + [{service: $svc, dry_run: true, action: "would_restart"}]' <<<"${results}")
            continue
        fi
        case "${t}" in
            xray)
                if [[ -x "${V2RAY_AGENT_ROOT}/xray/xray" ]] && ! run_lib_quiet "${V2RAY_AGENT_ROOT}/xray/xray" run -test -confdir "${V2RAY_AGENT_ROOT}/xray/conf"; then
                    json_err "${EXIT_RUNTIME}" "ERR_CONFIG_INVALID" "Xray config validation failed; aborting restart"
                fi
                run_lib_quiet handleXray stop transaction || json_err "${EXIT_RUNTIME}" "ERR_SERVICE_STOP" "Failed to stop xray"
                run_lib_quiet handleXray start transaction || json_err "${EXIT_RUNTIME}" "ERR_SERVICE_START" "Failed to start xray"
                results=$(jq '. + [{service: "xray", restarted: true}]' <<<"${results}")
                ;;
            singbox)
                run_lib_quiet handleSingBox stop transaction || json_err "${EXIT_RUNTIME}" "ERR_SERVICE_STOP" "Failed to stop sing-box"
                run_lib_quiet handleSingBox start transaction || json_err "${EXIT_RUNTIME}" "ERR_SERVICE_START" "Failed to start sing-box"
                results=$(jq '. + [{service: "singbox", restarted: true}]' <<<"${results}")
                ;;
            nginx)
                run_lib_quiet nginx -t || json_err "${EXIT_RUNTIME}" "ERR_CONFIG_INVALID" "Nginx config test failed; aborting restart"
                run_lib_quiet handleNginx stop || json_err "${EXIT_RUNTIME}" "ERR_SERVICE_STOP" "Failed to stop nginx"
                run_lib_quiet handleNginx start || json_err "${EXIT_RUNTIME}" "ERR_SERVICE_START" "Failed to start nginx"
                results=$(jq '. + [{service: "nginx", restarted: true}]' <<<"${results}")
                ;;
        esac
    done

    json_ok "$(jq -n --argjson dry_run "${DRY_RUN}" --argjson results "${results}" '{dry_run: $dry_run, results: $results}')"
}

cmd_service_logs() {
    CURRENT_CMD="service.logs"
    local core="xray" lines=50

    while (($# > 0)); do
        case "$1" in
            --core) core=${2:-}; shift 2 ;;
            --lines) lines=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown option for service logs: $1" ;;
        esac
    done

    [[ "${lines}" =~ ^[1-9][0-9]*$ ]] || json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --lines: ${lines}"

    local unit="" fallback_file=""
    case "${core}" in
        xray) unit="xray.service"; fallback_file="${V2RAY_AGENT_ROOT}/xray/error.log" ;;
        singbox) unit="sing-box.service"; fallback_file="${V2RAY_AGENT_ROOT}/sing-box/error.log" ;;
        nginx) unit="nginx.service"; fallback_file="/var/log/nginx/error.log" ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Invalid --core: ${core} (expected xray|singbox|nginx)" ;;
    esac

    local source_used="none" raw_logs=""
    if [[ -r "${fallback_file}" ]]; then
        source_used="${fallback_file}"
        raw_logs=$(tail -n "${lines}" "${fallback_file}" 2>/dev/null | strip_ansi || true)
    elif command -v journalctl >/dev/null 2>&1; then
        source_used="journalctl:${unit}"
        raw_logs=$(journalctl -u "${unit}" -n "${lines}" --no-pager 2>/dev/null | strip_ansi || true)
    fi

    local lines_json
    lines_json=$(printf '%s' "${raw_logs}" | jq -R . | jq -s '.')
    json_ok "$(jq -n --arg core "${core}" --arg source "${source_used}" --argjson lines "${lines_json}" \
        '{core: $core, source: $source, count: ($lines | length), lines: $lines}')"
}

# ==============================================================================
# Entrypoint
# ==============================================================================

main() {
    require_jq
    if (($# == 0)); then
        usage
        exit "${EXIT_ARGS}"
    fi

    # Parse leading global flags if provided before the subcommand
    while (($# > 0)); do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --show-secrets) SHOW_SECRETS=true; shift ;;
            --version)
                CURRENT_CMD="version"
                json_ok "$(jq -n --arg v "${CLI_VERSION}" '{version: $v}')"
                exit 0
                ;;
            -h|--help) usage; exit 0 ;;
            *) break ;;
        esac
    done

    (($# > 0)) || { usage; exit "${EXIT_ARGS}"; }

    local cmd=$1
    shift

    load_install_lib

    case "${cmd}" in
        preflight) cmd_preflight "$@" ;;
        status) cmd_status "$@" ;;
        xhttp) cmd_xhttp "$@" ;;
        sub) cmd_sub "$@" ;;
        user) cmd_user "$@" ;;
        cert) cmd_cert "$@" ;;
        install) cmd_install "$@" ;;
        self-install) cmd_self_install "$@" ;;
        service) cmd_service "$@" ;;
        *) json_err "${EXIT_ARGS}" "ERR_INVALID_ARGS" "Unknown command: ${cmd}" ;;
    esac
}

main "$@"
