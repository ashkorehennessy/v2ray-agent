---
name: v2ray-agent-cli
description: Use when deploying, inspecting, or managing proxy nodes (VLESS+XHTTP+TLS, VLESS+Reality+Vision, TUIC, AnyTLS, VLESS+WS+TLS, Hysteria2) on Linux or Alpine NAT/VPS servers using ashkorehennessy/v2ray-agent's non-interactive AI control plane (cli.sh / vasma-cli).
---

# v2ray-agent AI-Operable Server Setup (`vasma-cli`)

Deploy and manage **VLESS+XHTTP+TLS**, **VLESS+Reality+Vision**, and **TUIC** nodes deterministically via `cli.sh` (`vasma-cli`) without ever driving interactive menus or hardcoding menu numbers.

## Security & Secret Hygiene (Mandatory)

- Only operate on servers, domains, Cloudflare zones, and AWS accounts the user owns or authorizes.
- **Never ask the user to paste Cloudflare API tokens, SSH passwords, UUIDs, or private keys into chat.**
  - Have the user write the Cloudflare token directly on the target host (works on Alpine BusyBox `ash`, Debian, and Ubuntu, no echo, no shell history):
    ```sh
    umask 077 && stty -echo && printf "CF_Token: " && IFS= read -r t && stty echo && echo && printf "export CF_Token='%s'\n" "$t" > /root/.cf_token && unset t && echo "OK"
    ```
  - Source `/root/.cf_token` only inside the `cert issue` shell invocation (`. /root/.cf_token && vasma-cli cert issue ...`). Never `cat`, `echo`, or pass `CF_Token` as a CLI argument.
  - Remind the user to `rm -f /root/.cf_token` after `acme.sh` persists it into `~/.acme.sh/account.conf`.
- `cli.sh` redacts UUIDs, Reality keys, node URIs, and subscription URLs by default. Do **not** pass `--show-secrets` unless the user explicitly asks to see raw credentials/URIs.

## Protocol & Architecture Defaults

1. **VLESS+XHTTP+TLS (`xhttp_tls`)**: Primary daily / relay / CDN protocol (Xray-core; supports standalone coexistence alongside sing-box).
2. **VLESS+Reality+Vision (`reality_vision`)**: Primary direct TCP protocol.
   - **SNI policy**: Prefer `--reality-self-fallback` (your own domain backed by a local Nginx HTTPS fallback site) or a niche same-ASN TLS 1.3 + H2 neighbor domain. Avoid popular big-tech root domains (`www.microsoft.com`, `www.apple.com`, `gateway.icloud.com`) and never target Cloudflare-proxied domains.
3. **TUIC (`tuic`)**: Primary UDP/QUIC protocol (sing-box; preferred over Hysteria2 when ISPs rate-limit or block Hy2 ports).
4. **Optional Protocols (`anytls`, `vless_ws`, `hysteria2`)**: All run in `sing-box` reusing the same TLS certificate (`--anytls-port`, `--ws-port`/`--ws-path`, `--hy2-port`/`--hy2-up`/`--hy2-down`). Use `vless_ws` for single-threaded CDN bulk downloads or Mihomo compatibility; `anytls` as a non-Reality TCP fallback.
   - **Intuitive exact paths**: Passing `--xhttp-path` or `--ws-path` with a leading `/` (e.g. `/api/v1/stream`, `/ws/stream`) uses the path **verbatim** without appending `xHTTP`/`ws`. Bare strings without leading `/` keep legacy suffix behavior.
5. **Coexistence**: Requesting any `sing-box` protocol (`tuic`/`anytls`/`vless_ws`/`hysteria2`) alongside `xhttp_tls` automatically installs `sing-box` as `main_core` and `xray` standalone for `xhttp_tls`.

Use [resources/checklist.md](resources/checklist.md) to track inputs and verification checkpoints.

## Step 0: Initial Intake (Ask Upfront in One Turn)

Before touching the target server, ask the user once for any missing items from this compact list (skip items the user already provided):

1. **Target host & network type**: How to access the server (e.g. `ssh user@host -p port`, SSH config alias, an already-connected terminal session/manager if available, or running locally on the server), and whether it is a regular VPS or **NAT VPS** (if NAT, request the available TCP/UDP mapped port range).
2. **Origin domain, DNS & TLS**: Ask for the origin hostname, whether its `A` record (`DNS-only`) already points to the server, and which DNS provider hosts it.
   - **No domain**: You can still deploy standalone `reality_vision` (omit `--reality-self-fallback` and TLS protocols).
   - **Cloudflare DNS**: If TLS issuance via DNS-01 is needed, give the user the no-echo one-liner from *Security & Secret Hygiene* above (and the 4-step token creation guide in Step 3 if they don't have one yet) so they write `/root/.cf_token` directly on the host — never ask them to paste the token in chat.
   - **Other DNS providers / existing certs**: Existing valid certs can be placed at `/etc/v2ray-agent/tls/<ORIGIN_DOMAIN>.{crt,key}`; otherwise issue via `acme.sh` (DNS-01 for other providers or HTTP-01 on port-80 VPS) and verify with `vasma-cli cert status`.
3. **Protocols & HTTPS subscription**: Confirm the protocol set (default recommendation: `xhttp_tls` + `reality_vision` with `--reality-self-fallback` + `tuic`; optional: `anytls`, `vless_ws`, `hysteria2`) and whether to enable the Nginx HTTPS subscription endpoint (and on which port).
4. **Optional CDN split endpoint**: Whether to add a Cloudflare / CloudFront upstream-downstream split XHTTP endpoint (if yes, ask for the edge hostname and `*.cloudfront.net` distribution domain).
5. **Repo trust confirmation**: Confirm authorization to fetch `install.sh` and `cli.sh` from `https://github.com/ashkorehennessy/v2ray-agent`.

## Step 1: Bootstrap `vasma-cli` on Target Server

Before downloading remote scripts, confirm the source repository (`https://github.com/ashkorehennessy/v2ray-agent`) with the user.

```sh
mkdir -p /opt/v2ray-agent && \
curl -fsSL https://raw.githubusercontent.com/ashkorehennessy/v2ray-agent/master/install.sh -o /opt/v2ray-agent/install.sh && \
curl -fsSL https://raw.githubusercontent.com/ashkorehennessy/v2ray-agent/master/cli.sh -o /opt/v2ray-agent/cli.sh && \
chmod 700 /opt/v2ray-agent/install.sh /opt/v2ray-agent/cli.sh && \
/opt/v2ray-agent/cli.sh self-install
```

On minimal Alpine images, install baseline tools first if missing:
```sh
apk add --no-cache bash jq openssl iproute2-ss curl
```

## Step 2: Preflight & Current State

```sh
vasma-cli preflight --domain <ORIGIN_DOMAIN> --ports <XHTTP_PORT>,<REALITY_PORT>,<TUIC_PORT>
vasma-cli status
```

- For **NAT VPS** where external mapped ports differ from local ports or DNS points to a NAT CNAME, pass `--skip-port-check` if needed and record both `listen_port` and `advertise_port`.
- If `data.dns.matches_host_ip` is `false` (A record not configured yet), create a `DNS-only` A record pointing `<ORIGIN_DOMAIN>` to the server's public IP first (via your DNS console or the companion `cdn-proxy-fronting` skill's `cf_fronting.sh dns-upsert --proxied false`) before proceeding.
- Always verify `ok: true` and `data.ready: true` before mutating.

## Step 3: Issue TLS Certificate (Cloudflare DNS API or Existing Cert)

Required for `xhttp_tls`, `tuic`, `anytls`, `vless_ws`, `hysteria2`, and `--reality-self-fallback`. Works cleanly on NAT VPS without port 80.

- **If the user does not have a Cloudflare API token yet**, guide them to create a least-privilege token:
  1. Open `https://dash.cloudflare.com/profile/api-tokens` → **Create Token** → **Create Custom Token**.
  2. **Permissions**: `Zone` → `DNS` → `Edit` (only this single permission is needed for `cert issue`).
  3. **Zone Resources**: `Include` → `Specific zone` → `<ROOT_ZONE>`.
  4. Click **Continue to summary** → **Create Token**, then write it on the target host using the no-echo one-liner above (never paste into chat).
- **Non-Cloudflare DNS / existing cert**: Skip `--dns cf` if valid cert+key are already installed at `/etc/v2ray-agent/tls/<ORIGIN_DOMAIN>.{crt,key}` (or issued via `acme.sh` for another DNS provider / HTTP-01 on port 80), and confirm with `vasma-cli cert status --domain <ORIGIN_DOMAIN>`.

```sh
. /root/.cf_token && vasma-cli cert issue --domain <ORIGIN_DOMAIN> --dns cf
vasma-cli cert status --domain <ORIGIN_DOMAIN>
```

- Issues an `ec-384` Let's Encrypt cert and installs it into `/etc/v2ray-agent/tls/<ORIGIN_DOMAIN>.{crt,key}`.
- Idempotent: skips cleanly if an existing valid cert is already present.

## Step 4: Unattended Protocol Deployment

Always preview with `--dry-run` first:

```sh
vasma-cli install --dry-run \
  --protocols xhttp_tls,reality_vision,tuic \
  --domain <ORIGIN_DOMAIN> \
  --xhttp-port <XHTTP_PORT> \
  --advertise-address <ADVERTISE_HOST> \
  --advertise-port <ADVERTISE_PORT> \
  --reality-port <REALITY_PORT> --reality-self-fallback \
  --tuic-port <TUIC_PORT> --tuic-cc bbr
```

Then execute without `--dry-run`:

```sh
vasma-cli install \
  --protocols xhttp_tls,reality_vision,tuic \
  --domain <ORIGIN_DOMAIN> \
  --xhttp-port <XHTTP_PORT> \
  --advertise-address <ADVERTISE_HOST> \
  --advertise-port <ADVERTISE_PORT> \
  --reality-port <REALITY_PORT> --reality-self-fallback \
  --tuic-port <TUIC_PORT> --tuic-cc bbr
```

## Step 5: Optional CDN / Split XHTTP Endpoint & HTTPS Subscription

1. **Add Cloudflare / CloudFront split up/down XHTTP endpoint** (automatically attaches default `xmux` connection-reuse parameters and uses the exact `effective_path` from inbound JSON):
   ```sh
   vasma-cli xhttp add \
     --name <LABEL> \
     --address <UPSTREAM_HOST_OR_IP> --port <UPSTREAM_PORT> \
     --mode stream-up --alpn h2 \
     --dl-address <CLOUDFRONT_OR_CDN_HOST> --dl-port 443 \
     --dl-sni <DOWNSTREAM_SNI> \
     --replace --publish
   ```
   - For full Cloudflare Origin Rules / AWS CloudFront distribution setup and single-request origin verification, use the companion **`cdn-proxy-fronting`** skill (`skills/cdn-proxy-fronting/SKILL.md`), which hands back the exact `vasma-cli xhttp add` command.

2. **Enable Nginx HTTPS subscription endpoint** (optional, for PassWall2 / Clash / v2rayN auto-updates):
   ```sh
   vasma-cli sub enable --domain <ORIGIN_DOMAIN> --port <SUB_PORT>
   ```

## Step 6: Verification & Local Connectivity Check

1. On the server:
   ```sh
   vasma-cli status
   vasma-cli sub export
   ```
   Confirm `xray.running == true`, `sing_box.running == true` (if TUIC/sing-box installed), `cert.status == "valid"`, and note `effective_path` verbatim.

2. From the operator's local machine (zero secrets needed):
   ```bash
   # XHTTP+TLS (verify cert + h2 ALPN)
   echo | timeout 6 openssl s_client -connect <HOST>:<XHTTP_PORT> -servername <ORIGIN_DOMAIN> -alpn h2 2>&1 | grep -E 'CONNECTED|subject=|ALPN|Verify return code:'

   # Reality+Vision (verify fallback cert matches SNI)
   echo | timeout 6 openssl s_client -connect <HOST>:<REALITY_PORT> -servername <REALITY_SNI> 2>&1 | grep -E 'CONNECTED|subject=|Verify return code:'

   # TUIC (verify QUIC TLSv1.3 handshake)
   curl --http3-only -vk --max-time 6 https://<HOST>:<TUIC_PORT>/ 2>&1 | grep -E 'SSL connection|subject:|issuer:'
   ```

## Step 7: Standard Delivery / Handoff Report

When deployment and verification finish, deliver a concise redacted summary (never paste raw tokens, UUIDs, node URIs, or subscription URLs unless the user explicitly requests them):

1. **Host & Core Summary**: OS/init (`Debian systemd` / `Alpine OpenRC`), `main_core`, `coexistence`, and running status of `xray` / `sing-box` / `nginx`.
2. **Protocol & Port Table**: Each deployed protocol with listen port, NAT advertise port, SNI, verbatim `effective_path` (for XHTTP/WS), Reality fallback mode, and any CDN split endpoints.
3. **Certificate & Security Hygiene**: Domain, issuer, expiry date & remaining days, and confirmation that `/root/.cf_token` was deleted.
4. **Connectivity Verification**: Results of local `openssl s_client` / `curl` checks per port (plus CloudFront origin check if configured).
5. **User Self-Retrieval Commands** (for the user to run directly in their own terminal):
   - Fetch HTTPS subscription URLs (v2rayN / Mihomo / sing-box): `vasma-cli sub urls --show-secrets`
   - Export raw node URIs / configs: `vasma-cli sub export --show-secrets`
   - Open interactive menu anytime: `vasma`

## Troubleshooting Order

1. `vasma-cli status` — check core running state, coexistence mode, and `cert.status`.
2. NAT port mapping — verify external mapped port matches `advertise_port` and local listener matches `listen_port`.
3. Effective path & SNI — verify client path matches `effective_path` verbatim from `vasma-cli status` and SNI matches cert/distribution.
4. `vasma-cli service logs --core <xray|singbox|nginx> --lines 50`.
