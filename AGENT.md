# AGENT.md — AI-Operable Control Plane for v2ray-agent

This repository wraps the battle-tested `install.sh` (`vasma`) with a deterministic, non-interactive CLI (`cli.sh`) designed for AI agents.

**Never drive the interactive `vasma` / `install.sh` menu with hardcoded menu numbers.** Use `cli.sh` (`vasma-cli`) instead. For the full end-to-end deployment playbook, see [skills/v2ray-agent-cli/SKILL.md](skills/v2ray-agent-cli/SKILL.md).

## Priority Protocol Stack

1. **VLESS + XHTTP + TLS (`xhttp_tls`)**: Primary CDN / relay / daily protocol (Xray-core; supports standalone coexistence alongside sing-box).
2. **VLESS + Reality + Vision (`reality_vision`)**: Primary direct TCP protocol (Xray-core or sing-box, no TLS cert required).
   - **SNI / target hygiene**: Prefer **your own domain** ("self-impersonation" backed by a real local fallback site on port 443) or a niche same-ASN/same-region TLS 1.3 + H2 domain. Avoid popular big-tech root domains (`www.microsoft.com`, `www.apple.com`, `gateway.icloud.com`) and never target Cloudflare/CDN-proxied domains — big-tech SNIs on non-big-tech VPS ASNs (especially on non-443 ports) are much more likely to be blocked during sensitive periods.
3. **TUIC (`tuic`)**: Primary UDP/QUIC protocol (sing-box; preferred over Hysteria2 when ISPs rate-limit/block Hy2 ports).
4. **Optional / Compatibility Protocols (sing-box, share the same TLS cert)**:
   - **AnyTLS (`anytls`)**: Modern TCP fallback resistant to TLS-in-TLS length fingerprinting.
   - **VLESS + WS + TLS (`vless_ws`)**: For single-threaded CDN bulk downloads or legacy/Mihomo client compatibility.
   - **Hysteria2 (`hysteria2`)**: Optional UDP protocol for relay landings or networks without Hy2 port throttling.

> Coexistence rule: If a host runs **TUIC** (sing-box) and **XHTTP+TLS** (Xray) together, `sing-box` is `main_core` and `coexistence: true`. `cli.sh` handles both cores automatically.

## Output & Exit Code Contract

- **stdout**: Always a single JSON object:
  - Success: `{"ok": true, "command": "...", "data": {...}}`
  - Failure: `{"ok": false, "command": "...", "error": {"code": "...", "message": "...", "details": ...}}`
- **stderr**: Diagnostic logs only (ANSI-stripped).
- **Exit codes**:
  - `0` — Success
  - `2` — Invalid arguments / resource already exists
  - `3` — Preflight failed / permission or policy guard (e.g., custom cert cannot be acme-renewed)
  - `4` — Not installed / resource not found
  - `5` — Runtime / config validation failure (mutating operations roll back automatically)

## Secret Hygiene (Mandatory)

- `status`, `user list`, and `sub export` **redact UUIDs, Reality keys, and node URIs by default**.
- Only pass `--show-secrets` when the user explicitly requests raw URIs/UUIDs, and never echo raw tokens, UUIDs, or subscription URLs unnecessarily.
- Pass Cloudflare DNS API credentials via environment variables (e.g. `CF_Token`), never as CLI arguments.

## Recommended Agent Workflow

1. **Inspect before mutating**:
   ```bash
   ./cli.sh preflight --domain <origin_domain> --ports <ports>
   ./cli.sh status
   ```
   For **NAT VPS**, pass `--skip-port-check` (and note `listen_port` vs `advertise_port`).

2. **Preview writes with `--dry-run`**, then execute:
   ```bash
   ./cli.sh xhttp add --dry-run --name <label> --address <edge_host> --port 443 \
     --mode stream-up --alpn h2 --dl-address <cdn_domain> --dl-port 443 --replace
   ./cli.sh xhttp add --name <label> --address <edge_host> --port 443 \
     --mode stream-up --alpn h2 --dl-address <cdn_domain> --dl-port 443 --replace --publish
   ```
   - `cli.sh xhttp add` automatically attaches default `xmux` connection-reuse parameters to both upstream and downstream settings.
   - Always use `effective_path` from `cli.sh status` or `cli.sh xhttp list`. When passing `--xhttp-path` or `--ws-path` to `cli.sh install`, a leading `/` (e.g. `--xhttp-path /api/v1/stream`) is used **verbatim** without appending `xHTTP`/`ws`; a bare token (e.g. `demo`) keeps legacy `/demoxHTTP` / `/demows` behavior.

3. **Verify after changes**:
   ```bash
   ./cli.sh status
   ./cli.sh sub export --protocol xhttp_tls
   ```

## Command Reference

| Command | Purpose |
|---|---|
| `./cli.sh self-install [--bin /usr/local/bin/vasma-cli]` | Create global `vasma-cli` symlink |
| `./cli.sh preflight [--domain <d>] [--ports <p1,p2>] [--skip-port-check] [--skip-ip-check]` | Check root, OS/arch, dependencies, BBR, public IP, DNS match, port occupancy |
| `./cli.sh cert issue --domain <d> --dns cf [--ca letsencrypt\|zerossl] [--force]` | Issue ECC (`ec-384`) cert via Cloudflare DNS API (reads `CF_Token` from env) |
| `./cli.sh install --protocols xhttp_tls,reality_vision,tuic[,anytls,vless_ws,hysteria2] --domain <d> [--xhttp-port 11451] [--reality-port 11452 --reality-self-fallback] [--tuic-port 11465] [--anytls-port 11453] [--ws-port 11454] [--hy2-port 11466] [--dns cf]` | Unattended install (single-core Xray or `sing-box` + `xray` coexistence; `--reality-self-fallback` configures a local Nginx HTTPS fallback site) |
| `./cli.sh status [--show-secrets]` | Inspect cores, coexistence, service health, `xhttp_tls`/`reality_vision`/`tuic` ports & paths, cert & user count |
| `./cli.sh xhttp list` | Show XHTTP+TLS deployment (`entry_mode`, NAT `advertise_address:port`, `effective_path`) and custom CDN/split endpoints |
| `./cli.sh xhttp add --name <n> --address <h> [--port 443] [--mode packet-up\|stream-up\|auto] [--alpn h2\|h3\|h2,h3] [--sni <d>] [--dl-address <h> ...] [--replace] [--publish]` | Add or replace an XHTTP CDN/split endpoint with default `xmux` |
| `./cli.sh xhttp delete (--name <n> \| --index <i>) [--publish]` | Remove an XHTTP custom endpoint |
| `./cli.sh sub export [--user <key>] [--format uri\|clash\|singbox\|all] [--protocol xhttp_tls\|reality_vision\|tuic\|anytls\|vless_ws\|hysteria2\|all] [--show-secrets]` | Export filtered client profiles |
| `./cli.sh sub urls [--user <key>] [--show-secrets]` | Read-only display of published HTTPS subscription URLs (default / Mihomo / sing-box) |
| `./cli.sh sub publish` | Regenerate and publish local & Nginx subscriptions |
| `./cli.sh sub enable --domain <d> --port <p> [--salt <s>]` | Configure Nginx HTTPS subscription server and publish subscription URLs |
| `./cli.sh sub disable` | Remove Nginx subscription server config |
| `./cli.sh user list [--show-secrets]` | List users across Xray and sing-box inbounds |
| `./cli.sh user add --name <key> [--uuid <uuid>] [--publish]` | Atomically add a user across all installed inbounds (with config test & rollback) |
| `./cli.sh user delete (--name <key> \| --uuid <uuid>) [--publish]` | Atomically remove a user across all installed inbounds (with rollback) |
| `./cli.sh cert status [--domain <d>]` | Check TLS certificate source, expiry, and remaining days |
| `./cli.sh cert renew [--domain <d>] [--force]` | Renew acme.sh certificate if within threshold (or forced) |
| `./cli.sh service restart\|reload [--core xray\|singbox\|nginx\|all]` | Validate configs and restart services |
| `./cli.sh service logs [--core xray\|singbox\|nginx] [--lines 50]` | Fetch recent service log lines as JSON |

## Troubleshooting Order

When a generated profile fails to connect, verify in this order:
1. `./cli.sh status` — confirm `xray` / `sing_box` / `nginx` are `running: true` and `cert.status == "valid"`.
2. NAT port mapping — confirm `advertise_port` matches the provider's mapped external port and `listen_port` matches the local listener.
3. DNS & CDN layer — confirm Cloudflare record proxy state (proxied for CF fronting; DNS-only for CloudFront CNAME) and Origin Rule port rewrite.
4. Client fields — confirm `SNI`/`Host` matches the origin cert (or `*.cloudfront.net` for CloudFront) and `path` matches `effective_path` verbatim.
5. `./cli.sh service logs --core <xray|singbox|nginx> --lines 50`.
