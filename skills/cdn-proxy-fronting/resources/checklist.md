# CDN Proxy Fronting Checklist

## Inputs
- [ ] CDN provider: `Cloudflare` / `AWS CloudFront` / `Both`, plus direction (`full CDN` / `downstream-only` / `upstream-only`)
- [ ] Origin domain (`<ORIGIN_DOMAIN>`), target protocol (`xhttp_tls` / `vless_ws`), HTTPS port (`<ORIGIN_PORT>`), verbatim `effective_path`
- [ ] Origin TLS certificate valid for `<ORIGIN_DOMAIN>` (required for `Full (strict)` and CloudFront `https-only`)
- [ ] Cloudflare root zone (`<ROOT_ZONE>`) & desired edge hostnames
- [ ] User-provided preferred IP or edge hostname (no automated range scanning)
- [ ] Credential readiness: `~/.cf_token` written locally (never pasted in chat); `aws` CLI checked (install/login vs console fallback chosen)

## Verification
- [ ] DNS records kept `DNS-only` (`--proxied false`) for `<ORIGIN_DOMAIN>` and preferred IP aliases
- [ ] Cloudflare Origin Rule matches `http.host eq "<ORIGIN_DOMAIN>"` (plus `starts_with(http.request.uri.path, ...)` when sharing across protocols) → `<ORIGIN_PORT>` without clobbering other rules
- [ ] CloudFront distribution uses `https-only` + `TLSv1.2`, `CachingDisabled`, `AllViewerExceptHostHeader`, all 7 HTTP methods, and `Compress: false`
- [ ] Single-request `curl` verification confirms origin signature (`HTTP/2 404` for XHTTP, `400`/`404` for WS; not `521`, `530/1016`, or `403/1034`) and expected `x-amz-cf-pop` / `cf-ray`
- [ ] Matching `vasma-cli xhttp add ... --replace --publish` command generated (or `vless_ws` client override: `address` = preferred IP, `port` = 443, `sni`/`Host` = `<ORIGIN_DOMAIN>` or `<DIST>.cloudfront.net`)
- [ ] Temporary local JSON files removed; user reminded to clean up temporary `~/.cf_token` if no longer needed
