# Vaultwarden behind Caddy with DNS-01 certificates

A Docker Compose template that runs [Vaultwarden](https://github.com/dani-garcia/vaultwarden)
(a lightweight Bitwarden-compatible server) behind [Caddy](https://caddyserver.com/)
with publicly trusted TLS certificates obtained through the ACME **DNS-01**
challenge. The same Caddyfile serves further self-hosted apps by hostname.

**Testing status:** Statically validated. `compose.yaml` passes yamllint and
the Caddyfile and Dockerfile were reviewed by hand. No compose engine or Caddy
binary was available offline, so the template was not rendered, built or
started as part of this repository's tests.

## Why DNS-01

The default HTTP-01 challenge needs the host to be reachable from the internet
on port 80. DNS-01 instead proves control of the domain by creating a TXT
record through the DNS provider's API. That makes it the usual choice for
homelab services that should only be reachable on the LAN or over a VPN: no
port forwarding is required, and the certificate is still trusted by every
client, which Bitwarden apps need.

The approach adapts the public Caddy documentation pattern: a custom Caddy
build that includes a `caddy-dns` provider module (built with `xcaddy`, as
described for the official Docker image) plus the `dns` option of the `tls`
directive.

## Files

| File | Purpose |
|---|---|
| `compose.yaml` | Vaultwarden and the custom Caddy build on a shared `proxy` network |
| `Dockerfile` | Builds Caddy with the DNS provider module named in `.env` |
| `Caddyfile` | Site definitions, DNS-01 TLS snippet, per-site logs, LAN-only restriction (on by default for Vaultwarden) |
| `.env.example` | All variables, including the DNS provider selection |

## DNS provider (variable)

The DNS provider is not hard-coded. Three variables select it:

| Variable | Meaning | Example |
|---|---|---|
| `ACME_DNS_PROVIDER` | Provider name used by the `dns` directive | `cloudflare` |
| `CADDY_DNS_MODULE` | Go module compiled into Caddy | `github.com/caddy-dns/cloudflare` |
| `ACME_DNS_API_TOKEN` | Credential that can edit TXT records in the zone | (secret) |

The Caddyfile uses `dns {$ACME_DNS_PROVIDER} {env.ACME_DNS_API_TOKEN}`, which
fits providers that take a single credential (for example Cloudflare API
tokens or GoDaddy `key:secret`). Providers that need several fields use a
block form; replace the `dns` line in the `(dns_tls)` snippet following the
provider module's README. Use the narrowest credential the provider offers
(for Cloudflare, a token limited to DNS edit on the one zone).

## Setup

1. Create a DNS record for `VAULT_DOMAIN` that points to the host. For
   LAN-only use, a record in your local DNS (or a public record pointing to a
   private address) is enough. The zone itself must be hosted by the DNS
   provider you configure.
2. Configure:

   ```bash
   cd stacks/vaultwarden-caddy
   cp .env.example .env
   chmod 600 .env
   "${EDITOR:-nano}" .env
   ```

3. Build and start:

   ```bash
   docker compose build
   docker compose up -d
   docker compose logs -f caddy     # watch for "certificate obtained successfully"
   ```

4. Open `https://<VAULT_DOMAIN>`, create your account, then keep
   `VW_SIGNUPS_ALLOWED=false` (or set it back) and `docker compose up -d`.

## Adding more sites

Every service that should be published joins the `proxy` network (declare it
as an external network named `${PROXY_NETWORK_NAME}` in that service's own
compose file) and gets a site block:

```caddyfile
git.example.com {
	import dns_tls
	import site_log forgejo
	encode zstd gzip
	reverse_proxy forgejo:3000
}
```

Add the matching DNS record, then reload Caddy:

```bash
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

## Restricting to the LAN

The Vaultwarden site imports `lan_only` by default, which answers `403` to clients
outside `LAN_CIDRS` (default `private_ranges`). Add `import lan_only` to any other
site block that should stay private. If clients reach Caddy through another
proxy or NAT that hides their address, configure Caddy's `trusted_proxies`
first, otherwise every request appears to come from that proxy.

## Troubleshooting

| Symptom | Check |
|---|---|
| `module not registered: dns.providers.<name>` | `CADDY_DNS_MODULE` does not match `ACME_DNS_PROVIDER`; rebuild with `docker compose build --no-cache caddy` |
| Challenge fails with propagation or timeout errors | Increase `propagation_delay`/`propagation_timeout`; check the token's zone permissions |
| Bitwarden clients do not live-sync | Use Vaultwarden 1.29 or later (WebSockets on the main port); older guides proxy `/notifications/hub` to port 3012, which current releases no longer use |

## Backups

Back up `vw-data/` (database, attachments, keys) regularly, for example with
`docker compose stop vaultwarden`, a copy of the folder, then
`docker compose start vaultwarden`. `caddy_data/` holds certificates and the
ACME account and can be recreated.

## Security notes

- Ports published by Docker bypass host firewalls such as ufw and firewalld.
  With the default `HTTP_BIND`/`HTTPS_BIND` of `0.0.0.0`, Caddy accepts
  connections from anything that can route to the host, and only the
  `lan_only` filter stands between those clients and the vault. Bind to the
  host's LAN address where possible, and keep the vault off the internet
  unless you have a specific reason and further protection in front of it.

- `.env` holds the DNS API credential; keep it `chmod 600` and out of version
  control. Anyone with that credential can change records in the zone.
- Consider enabling the Vaultwarden admin page only with a hashed
  `ADMIN_TOKEN` (see the Vaultwarden documentation) and leaving it disabled
  otherwise.
