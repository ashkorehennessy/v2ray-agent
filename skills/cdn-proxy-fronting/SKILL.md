---
name: cdn-proxy-fronting
description: Use when configuring Cloudflare DNS records, Cloudflare Origin Rules for non-standard origin ports, or AWS CloudFront distributions for XHTTP/WS proxy fronting, verifying single-request origin reachability/POPs, and generating the matching vasma-cli xhttp add command.
---

# CDN Proxy Fronting (`Cloudflare` & `AWS CloudFront`)

Configure Cloudflare (DNS + Origin Rules) and AWS CloudFront distributions in front of a proxy origin server (such as one deployed via `v2ray-agent-cli` / `vasma-cli`), verify origin reachability with a single lightweight request, and hand off the exact `vasma-cli xhttp add` command.

This skill is **tool-agnostic and zero-plugin-dependency**: it works with plain `curl`, `jq`, and `aws` CLI (or falls back cleanly to exact console steps), while still allowing an already-installed Cloudflare or AWS MCP server if present.

## Security, Secret Hygiene & Compliance (Mandatory)

1. **No bulk IP scanning or bandwidth probing**:
   - Never run CIDR range scanners or bulk download speed tests against Cloudflare or AWS CloudFront IP ranges (which may violate AWS AUP or trigger Cloudflare abuse/rate limits).
   - Accept user-provided preferred IPs or edge hostnames only, and perform **single-request** lightweight `curl` verification.
2. **Never ask the user to paste API tokens or AWS keys into chat**:
   - **Cloudflare API Token** (least privilege: single Zone **`DNS:Edit`** + **`Origin Rules:Edit`**; `Zone Settings:Read` is optional):
     Have the user write it directly to `~/.cf_token` with no echo:
     ```sh
     umask 077 && stty -echo && printf "CF_Token: " && IFS= read -r t && stty echo && echo && printf "export CF_Token='%s'\n" "$t" > ~/.cf_token && unset t && echo "OK"
     ```
     Source `~/.cf_token` only inside the command invocation (`. ~/.cf_token && ...`). Never `cat`, `echo`, or pass `CF_Token` as a CLI argument.
   - **AWS Credentials** (least privilege IAM: `CloudFrontFullAccess` / `cloudfront:*` only):
     Prefer short-lived browser login (`aws login` or `aws sso login`) on desktop; on headless servers use existing `~/.aws/credentials` or have the user run `aws configure` directly in their own terminal. Never print Access Key IDs or Secret Access Keys.
3. **Always preview mutations first**: Run `--dry-run` (for Cloudflare) or show the exact distribution config summary (for CloudFront) before mutating production DNS, rulesets, or distributions.

Use [resources/checklist.md](resources/checklist.md) to track inputs and verification checkpoints.

## Step 0: Initial Intake (Ask Upfront in One Turn)

Before touching Cloudflare or AWS, ask once for any missing items (skip items already provided):

1. **CDN provider & traffic topology**:
   - **Cloudflare** (Origin kept `DNS-only` + Origin Rule for non-standard origin port + user-provided preferred IP)
   - **AWS CloudFront** (Distribution with custom HTTPS origin port + user-provided preferred IP or `*.cloudfront.net`)
   - *(Can be combined; both support `xhttp_tls` — full CDN, downstream-only, or upstream-only — as well as `vless_ws`.)*
2. **Origin details**: Origin domain (e.g. `hkg2.1080999.xyz`), target protocol (`xhttp_tls` / `vless_ws`), origin HTTPS port (e.g. `11451` / `11454`), and verbatim `effective_path` (e.g. `/api/v1/stream` or `/ws/stream`).
3. **DNS & user-provided preferred IP**:
   - Cloudflare root zone (e.g. `1080999.xyz`) and user-provided preferred IP/hostname (e.g. `cfnrt.1080999.xyz` / `cft-cu-nrt.1080999.xyz`).
   - Existing `*.cloudfront.net` distribution ID/domain if updating rather than creating.
4. **Handoff target**: Whether to only output the `vasma-cli xhttp add` / `vless_ws` client settings, or also apply `vasma-cli xhttp add` on the origin server afterward.

## Step 1: Cloudflare DNS & Origin Rules (API Helper / Console Fallback)

First check whether `~/.cf_token` exists (or `CF_Token` / `CLOUDFLARE_API_TOKEN` is set in the environment, or a Cloudflare MCP server is available):

```sh
test -s ~/.cf_token
```

### Branch A: No `~/.cf_token` found (Ask First — Mandatory)

Do **not** ask the user to paste a token into chat. Ask the user directly:

> 未检测到 `~/.cf_token`。你希望：
> 1. **现在在本机终端无回显写入 Cloudflare API Token**（权限只需单 Zone 的 `DNS:Edit` + `Origin Rules:Edit`，随后由我用 `cf_fronting.sh` 自动完成配置），还是
> 2. **直接给出 Cloudflare 控制台最小操作步骤**（你在网页配完后告诉我，我继续做回源验收）？

- **If the user chooses (1) API Token**:
  - If they do not have a suitable token yet, guide them to create a least-privilege custom token:
    1. Open `https://dash.cloudflare.com/profile/api-tokens` → **Create Token** → **Create Custom Token**.
    2. Under **Permissions**, add:
       - `Zone` → `DNS` → `Edit`
       - `Zone` → `Origin Rules` → `Edit`
       - *(Optional)* `Zone` → `Zone Settings` → `Read`
    3. Under **Zone Resources**, select `Include` → `Specific zone` → `<ROOT_ZONE>`.
    4. Click **Continue to summary** → **Create Token**, then copy the token (never paste it into chat).
  - Give them the no-echo one-liner from *Security, Secret Hygiene & Compliance* above to write `~/.cf_token`, wait for confirmation, then proceed with **Branch B**.
- **If the user chooses (2) Console Steps**: Give these exact parameters and wait for confirmation before Step 3 verification:
  1. **DNS → Records**: Ensure `<ORIGIN_DOMAIN>` points to `<ORIGIN_IP>` with **Proxy status = DNS only (grey cloud)** (and optional A record for `<PREFERRED_HOST>` → `<USER_PREFERRED_IP>`, also **DNS only**).
  2. **Rules → Origin Rules → Create rule**:
     - **Incoming requests match**: Custom filter expression — `Hostname equals <ORIGIN_DOMAIN>` (plus `AND URI Path starts with <EFFECTIVE_PATH>` when sharing one hostname across `xhttp_tls` and `vless_ws`).
     - **Destination Port**: `Rewrite to` → `<ORIGIN_PORT>` (e.g. `11451` for XHTTP, `11454` for WS).
     - Click **Deploy**.

### Branch B: `~/.cf_token` is present (REST API v4 via `scripts/cf_fronting.sh`)

Use the bundled idempotent helper [`scripts/cf_fronting.sh`](scripts/cf_fronting.sh) (requires only `bash`, `curl`, `jq`). If an already-installed Cloudflare MCP server supports DNS + Origin Rulesets and the user prefers it, you may use it instead.

1. **Inspect Zone (optional settings check)**:
   ```sh
   . ~/.cf_token && scripts/cf_fronting.sh zone-info --zone <ROOT_ZONE>
   ```
   If `Zone Settings:Read` is granted, confirm `ssl` is `strict` (`Full (strict)`), `http2` is `on`, and `websockets` is `on` (for `vless_ws`). If settings report `"unreadable"`, do **not** block — proceed as long as `zone_id` resolves.

2. **Upsert DNS records (`--dry-run` first, then apply — keep all records `DNS-only` / `--proxied false`)**:
   - Origin A record (`DNS-only`):
     ```sh
     . ~/.cf_token && scripts/cf_fronting.sh dns-upsert --dry-run \
       --zone <ROOT_ZONE> --name <ORIGIN_DOMAIN> --type A --content <ORIGIN_IP> --proxied false
     ```
   - User-provided preferred IP record (`DNS-only`, optional alias):
     ```sh
     . ~/.cf_token && scripts/cf_fronting.sh dns-upsert --dry-run \
       --zone <ROOT_ZONE> --name <PREFERRED_HOST> --type A --content <USER_PREFERRED_IP> --proxied false
     ```
   Re-run without `--dry-run` after reviewing the plan.

3. **Upsert Origin Rule for non-standard origin port (NAT / custom HTTPS port)**:
   > **Why Origin Rules & why `DNS-only` works?** Cloudflare's edge (including preferred IPs) only accepts fixed HTTPS ports (`443`, `2053`, `2083`, `2087`, `2096`, `8443`) and forwards to the origin on the **same** port by default. As long as the zone has Cloudflare Universal SSL (`*.<ROOT_ZONE>`), keeping `<ORIGIN_DOMAIN>` as `DNS-only` still lets Cloudflare edge terminate TLS and apply Origin Rules when clients connect via a preferred IP with SNI `<ORIGIN_DOMAIN>` — without breaking direct Reality/TUIC/subscribe or CloudFront:
   > ```text
   > Client --(:443 via CF preferred IP, SNI=<ORIGIN_DOMAIN>)--> Cloudflare Edge --(Origin Rule: host + path prefix)--> NAT Origin (:11451 XHTTP / :11454 WS)
   > ```

   Preserves all other rules in the zone's `http_request_origin` ruleset and idempotently adds or updates the rule. Pass `--path-prefix` to route multiple protocols (`xhttp_tls` + `vless_ws`) on the **same** `<ORIGIN_DOMAIN>` to different origin ports by URI path prefix:
   ```sh
   # Host-only rewrite (single protocol on this hostname)
   . ~/.cf_token && scripts/cf_fronting.sh origin-rule-upsert --dry-run \
     --zone <ROOT_ZONE> --host <ORIGIN_DOMAIN> --origin-port <ORIGIN_PORT>

   # Host + URI path prefix rewrite (recommended when sharing <ORIGIN_DOMAIN> across xhttp_tls + vless_ws)
   . ~/.cf_token && scripts/cf_fronting.sh origin-rule-upsert --dry-run \
     --zone <ROOT_ZONE> --host <ORIGIN_DOMAIN> --path-prefix <XHTTP_PATH> --origin-port <XHTTP_PORT>
   . ~/.cf_token && scripts/cf_fronting.sh origin-rule-upsert --dry-run \
     --zone <ROOT_ZONE> --host <ORIGIN_DOMAIN> --path-prefix <WS_PATH> --origin-port <WS_PORT>
   ```
   Re-run without `--dry-run` to apply.

## Step 2: AWS CloudFront Distribution (CLI / Install Prompt / Console Fallback)

First check whether `aws` CLI is installed and authenticated:

```sh
command -v aws >/dev/null 2>&1 && aws sts get-caller-identity --output json
```

### Branch A: `aws` CLI is NOT installed or NOT authenticated (Ask First — Mandatory)

Do **not** install `aws` CLI silently. Ask the user directly (if `aws` is already installed but unauthenticated, skip the install step and ask whether to log in now or use console steps):

> 未检测到已登录的 `aws` CLI。你希望：
> 1. **现在安装（如未装）并在本机登录配置 `aws` CLI**（随后由我自动创建/更新 CloudFront 分配），还是
> 2. **直接给出 AWS 控制台最小配置步骤**（你在控制台点完后把 `*.cloudfront.net` 域名发给我继续验收）？

- **If the user chooses (1) Install & Login**:
  - Install official AWS CLI v2 without requiring sudo (Linux example):
    ```sh
    arch="$(uname -m)" && mkdir -p ~/.local/aws-cli ~/.local/bin /tmp/awscli-install && \
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${arch}.zip" -o /tmp/awscli-install/awscliv2.zip && \
    unzip -qo /tmp/awscli-install/awscliv2.zip -d /tmp/awscli-install && \
    /tmp/awscli-install/aws/install --install-dir "$HOME/.local/aws-cli" --bin-dir "$HOME/.local/bin" --update && \
    rm -rf /tmp/awscli-install
    ```
    *(macOS: `brew install awscli`)*
  - Ask the user to authenticate in their own terminal — **never paste keys into chat**:
    - **Desktop with browser (preferred)**: run `aws login` (or `aws sso login`) using a least-privilege IAM user (`CloudFrontFullAccess`) for short-lived credentials without static access keys.
    - **Headless server**: run `aws configure` with a least-privilege IAM user access key (`CloudFrontFullAccess`, default region `us-east-1`, output `json`).
  - Verify with `aws sts get-caller-identity`, then continue with **Branch B**.
- **If the user chooses (2) Console Steps**:
  Give these exact parameters and wait for the deployed `*.cloudfront.net` domain:
  1. **Origin domain**: `<ORIGIN_DOMAIN>` (origin must have a valid public TLS cert matching this domain)
  2. **Protocol**: `HTTPS only`, **HTTPS port**: `<ORIGIN_PORT>`, **Minimum origin SSL protocol**: `TLSv1.2`
  3. **Default cache behavior**:
     - Viewer protocol policy: `HTTPS only`
     - Allowed HTTP methods: `GET, HEAD, OPTIONS, PUT, POST, PATCH, DELETE`
     - Cache policy: `CachingDisabled` (`4135ea2d-6df8-44a3-9df3-4b5a84be39ad`)
     - Origin request policy: `AllViewerExceptHostHeader` (`b689b0a8-53d0-40ab-baf2-68738e2966ac`)
  4. **Settings**:
     - Supported HTTP versions: `HTTP/2` (optionally `HTTP/3`)
     - Price class: `Use all edge locations (best performance)` (or `Use North America, Europe, Asia, Middle East, and Africa` per cost preference)
     - WAF: `Do not enable security protections` (unless explicitly desired)
  5. Wait until Status changes from `Deploying` to `Enabled`, then provide the `*.cloudfront.net` domain name.

### Branch B: `aws` CLI IS installed and authenticated (or AWS MCP is available)

1. Render [`resources/cloudfront-distribution-template.json`](resources/cloudfront-distribution-template.json) with:
   - `CallerReference`: unique timestamp/label (e.g. `xhttp-<ORIGIN_DOMAIN>-<EPOCH>`)
   - `Comment`: `<ORIGIN_DOMAIN>:<ORIGIN_PORT> XHTTP fronting`
   - `Origins.Items[0].DomainName`: `<ORIGIN_DOMAIN>`
   - `Origins.Items[0].CustomOriginConfig.HTTPSPort`: `<ORIGIN_PORT>`
   - `PriceClass`: `PriceClass_All` (default) or user choice
2. Show the rendered summary (origin domain, HTTPS port, cache/origin-request policy IDs, price class) and confirm before running:
   - **Create new distribution**:
     ```sh
     aws cloudfront create-distribution --distribution-config file:///tmp/cf-dist-config.json \
       --query 'Distribution.{Id:Id,DomainName:DomainName,Status:Status}' --output json
     ```
   - **Update existing distribution** (re-point origin domain/port safely using `ETag`):
     ```sh
     aws cloudfront get-distribution-config --id <DIST_ID> --output json > /tmp/cf-dist-get.json
     # Extract ETag and update Origins.Items[0].DomainName & CustomOriginConfig.HTTPSPort via jq
     aws cloudfront update-distribution --id <DIST_ID> --if-match "<ETAG>" \
       --distribution-config file:///tmp/cf-dist-updated.json \
       --query 'Distribution.{Id:Id,DomainName:DomainName,Status:Status}' --output json
     ```
   - Wait for deployment if desired (`aws cloudfront wait distribution-deployed --id <DIST_ID>`), and clean up temporary `/tmp/cf-dist-*.json` files.

## Step 3: Single-Request Origin & POP Verification

Run **one** lightweight verification request per configured endpoint (no loops or bulk probes):

```sh
# CloudFront via user-provided preferred host/IP
scripts/cf_fronting.sh verify-cloudfront \
  --dist <DIST_DOMAIN>.cloudfront.net \
  --path <EFFECTIVE_PATH> \
  --resolve-host <USER_PREFERRED_HOST_OR_IP>

# Cloudflare via user-provided preferred IP/host (origin kept DNS-only)
scripts/cf_fronting.sh verify-cf \
  --host <ORIGIN_DOMAIN> \
  --path <EFFECTIVE_PATH> \
  --connect-host <CF_PREFERRED_IP_OR_HOST>
```

Expected response diagnostics:
- **Healthy XHTTP+TLS**: `HTTP/2 404` (Xray rejects bare GET on XHTTP endpoint, proving TLS + H2 + origin reachability succeeded)
- **Healthy VLESS+WS+TLS**: `HTTP/1.1 400` / `HTTP/2 400` or `404` from origin (non-WebSocket GET reaches sing-box WS inbound through the CDN)
- **CloudFront headers**: `x-amz-cf-pop` matches expected region (e.g. `NRT*`, `HKG*`, `ORD*`) and `x-cache: Error from cloudfront`
- **Cloudflare headers & troubleshooting**:
  - `cf-ray` suffix shows actual edge colo (e.g. `-SIN`, `-NRT`)
  - `HTTP/2 521` → Cloudflare reached edge but origin port refused/timed out (check Origin Rule port or whether it has propagated yet)
  - `HTTP/2 530` (`Error 1016`) → origin DNS record missing or unresolvable
  - `HTTP/2 403` (`server: cloudflare`) or `Error 1034` → preferred IP/range is rejected by Cloudflare edge; switch to another preferred IP or CloudFront

> **Do not stop after Step 3.** Once origin verification succeeds, immediately continue to **Step 4** (apply `vasma-cli xhttp add ... --replace --publish` on the origin server if authorized, or output the exact client config) and **Step 5** (final delivery report). Only pause before Step 4 if the user has not yet provided their preferred IP/hostname or server access.

## Step 4: Handoff to `v2ray-agent-cli` (`vasma-cli`) / Client Config

Both **Cloudflare** (`<CDN_SNI> = <ORIGIN_DOMAIN>`) and **AWS CloudFront** (`<CDN_SNI> = <DIST_DOMAIN>.cloudfront.net`, or custom CNAME if configured) follow the exact same symmetric client wiring, using a user-provided preferred IP/hostname as `<CDN_CONNECT_ADDR>`:

### Mode A: `xhttp_tls` via `vasma-cli xhttp add` (auto-attaches verbatim `effective_path` + `xmux`)
- **Full CDN (both upstream & downstream via Cloudflare or CloudFront; add `--dl-*` for explicit split up/down over the same or another preferred IP)**:
  ```sh
  vasma-cli xhttp add \
    --name <LABEL> \
    --address <CDN_CONNECT_ADDR> --port 443 \
    --mode packet-up --alpn h2 \
    --sni <CDN_SNI> --host <CDN_SNI> \
    --dl-address <CDN_CONNECT_ADDR> --dl-port 443 \
    --dl-sni <CDN_SNI> \
    --replace --publish
  ```
- **Downstream-only CDN (direct upstream to origin + downstream via Cloudflare or CloudFront)**:
  ```sh
  vasma-cli xhttp add \
    --name <LABEL> \
    --address <ORIGIN_DOMAIN> --port <ORIGIN_PORT> \
    --mode stream-up --alpn h2 \
    --dl-address <CDN_CONNECT_ADDR> --dl-port 443 \
    --dl-sni <CDN_SNI> \
    --replace --publish
  ```
- **Cross-CDN / Upstream-only CDN (upstream via one CDN + downstream direct or via the other CDN)**:
  ```sh
  vasma-cli xhttp add \
    --name <LABEL> \
    --address <CDN_CONNECT_ADDR> --port 443 \
    --mode packet-up --alpn h2 \
    --sni <CDN_SNI> --host <CDN_SNI> \
    --dl-address <DOWNSTREAM_ADDR> --dl-port <DOWNSTREAM_PORT> \
    --dl-sni <DOWNSTREAM_SNI> \
    --replace --publish
  ```

### Mode B: `vless_ws` (WebSocket over Cloudflare or CloudFront)
- Ensure the CDN routes to `<WS_PORT>` (Cloudflare: Origin Rule + `websockets: on`; CloudFront: origin `HTTPSPort = <WS_PORT>` with `CachingDisabled` + `AllViewerExceptHostHeader`, which passes WebSocket Upgrade natively).
- In the client (PassWall2 / Mihomo / v2rayN), keep the existing UUID and set:
  - `address`: `<CDN_CONNECT_ADDR>` (user-provided preferred IP/host, or `<CDN_SNI>`)
  - `port`: `443`
  - `sni` & `Host`: `<CDN_SNI>` (`<ORIGIN_DOMAIN>` for Cloudflare, `<DIST_DOMAIN>.cloudfront.net` for CloudFront)
  - `path`: `<WS_EFFECTIVE_PATH>` (verbatim from `vasma-cli status`)

## Step 5: Standard Delivery Report

Summarize cleanly without exposing any API tokens or AWS credentials:
1. **Cloudflare Changes**: Zone, upserted DNS-only records, Origin Rule (`host` + `path_prefix` → `origin_port`), total rules preserved.
2. **CloudFront Distribution**: Distribution ID, `*.cloudfront.net` domain, origin `<ORIGIN_DOMAIN>:<ORIGIN_PORT>`, policies (`CachingDisabled` + `AllViewerExceptHostHeader`), status.
3. **Verification Results**: HTTP status, `x-amz-cf-pop` / `cf-ray`, and confirmation that origin Xray/sing-box responded.
4. **Next Command**: Ready-to-run `vasma-cli xhttp add ...` command (or confirmation if already applied) and reminder to keep `~/.cf_token` clean (`rm -f ~/.cf_token` if temporary).
