#!/bin/sh

set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
script_path="${repo_dir}/scripts/alpine-bbr-fq.sh"

run_alpine_cycle() {
    arch=$1
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir}"' EXIT

    mkdir -p "${tmp_dir}/etc/sysctl.d" "${tmp_dir}/etc/modules-load.d"
    cat >"${tmp_dir}/etc/os-release" <<'EOF'
ID=alpine
VERSION_ID=3.25.1
EOF
    cat >"${tmp_dir}/etc/sysctl.conf" <<'EOF'
net.core.default_qdisc=pfifo_fast
net.ipv4.tcp_congestion_control=cubic
EOF

    TCPX_ROOT="${tmp_dir}" \
    TCPX_OS_RELEASE="${tmp_dir}/etc/os-release" \
    TCPX_ARCH="${arch}" \
    TCPX_DRY_RUN=1 \
    TCPX_ASSUME_KEYS=1 \
    sh "${script_path}" apply

    config="${tmp_dir}/etc/sysctl.d/99-zz-tcpx-alpine.conf"
    modules="${tmp_dir}/etc/modules-load.d/tcpx-bbr-fq.conf"
    grep -q '^net.core.default_qdisc = fq$' "${config}"
    grep -q '^net.ipv4.tcp_congestion_control = bbr$' "${config}"
    grep -q '^tcp_bbr$' "${modules}"
    grep -q '^sch_fq$' "${modules}"
    if grep -Eq 'tcp_congestion_control|default_qdisc' "${tmp_dir}/etc/sysctl.conf"; then
        printf 'conflicting settings were not removed (%s)\n' "${arch}" >&2
        exit 1
    fi

    TCPX_ROOT="${tmp_dir}" TCPX_OS_RELEASE="${tmp_dir}/etc/os-release" TCPX_ARCH="${arch}" \
        TCPX_DRY_RUN=1 TCPX_ASSUME_KEYS=1 sh "${script_path}" remove
    grep -q '^net.core.default_qdisc=pfifo_fast$' "${tmp_dir}/etc/sysctl.conf"
    grep -q '^net.ipv4.tcp_congestion_control=cubic$' "${tmp_dir}/etc/sysctl.conf"
    [ ! -e "${config}" ]
    [ ! -e "${modules}" ]

    rm -rf "${tmp_dir}"
    trap - EXIT
}

run_alpine_cycle aarch64
run_alpine_cycle x86_64

# Verify non-Alpine OS is rejected
tmp_dir=$(mktemp -d)
trap 'rm -rf "${tmp_dir}"' EXIT
mkdir -p "${tmp_dir}/etc"
cat >"${tmp_dir}/etc/os-release" <<'EOF'
ID=debian
VERSION_ID="12"
EOF
if TCPX_ROOT="${tmp_dir}" TCPX_OS_RELEASE="${tmp_dir}/etc/os-release" TCPX_ARCH=x86_64 \
    TCPX_DRY_RUN=1 TCPX_ASSUME_KEYS=1 sh "${script_path}" apply >/dev/null 2>&1; then
    printf 'non-Alpine OS was accepted\n' >&2
    exit 1
fi

printf 'alpine bbr+fq tests passed\n'
