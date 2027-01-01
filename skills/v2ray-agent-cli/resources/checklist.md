# v2ray-agent CLI Deployment Checklist

Private working checklist for deploying a node with `vasma-cli`. Keep real tokens, UUIDs, and raw subscription URLs out of chat logs.

## Inputs

- `<HOST_LABEL>`:
- `<OS_AND_INIT>` (e.g. Alpine OpenRC / Debian systemd):
- `<PUBLIC_IP_OR_NAT_HOST>`:
- `<SSH_PORT>`:
- `<ORIGIN_DOMAIN>`:
- `<XHTTP_PORT>` (listen / external mapped):
- `<REALITY_PORT>` (listen / external mapped):
- `<REALITY_SNI>` (prefer `--reality-self-fallback` with `<ORIGIN_DOMAIN>`):
- `<TUIC_PORT>` (UDP listen / external mapped):
- `<OPTIONAL_PORTS>` (optional: `anytls`, `vless_ws` + `--ws-path`, `hysteria2`):
- `<SUB_PORT>` (optional Nginx HTTPS subscription port):
- `<CF_TOKEN_FILE>`: `/root/.cf_token` (mode `600`, written directly by user)

## Execution Checkpoints

- [ ] `cli.sh` and `install.sh` installed to `/opt/v2ray-agent/` and `vasma-cli` symlinked via `self-install`.
- [ ] `vasma-cli preflight` returned `ready: true`.
- [ ] TLS `ec-384` certificate issued via Cloudflare DNS-01 (`vasma-cli cert status` shows `valid`).
- [ ] `/root/.cf_token` deleted after `acme.sh` saved credentials to `~/.acme.sh/account.conf`.
- [ ] `vasma-cli install --dry-run` reviewed and actual `install` succeeded.
- [ ] Optional: `vasma-cli xhttp add --replace --publish` added CDN / split up-down endpoints with default `xmux`.
- [ ] Optional: `vasma-cli sub enable` enabled Nginx HTTPS subscription server.
- [ ] `vasma-cli status` shows all expected cores running and `effective_path` recorded.
- [ ] Local connectivity verified via `openssl s_client` (TCP/TLS + Reality) and `curl --http3-only` (UDP/TUIC).
