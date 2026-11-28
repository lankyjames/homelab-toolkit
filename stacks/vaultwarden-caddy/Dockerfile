# Caddy with a DNS provider module, built with xcaddy (the "adding custom
# Caddy modules" pattern from the official Caddy image documentation).
#
# CADDY_DNS_MODULE is the Go module path of the provider, for example
#   github.com/caddy-dns/cloudflare
#   github.com/caddy-dns/godaddy
# See https://caddyserver.com/docs/modules/ (search "dns.providers").

ARG CADDY_VERSION=2.10

FROM docker.io/library/caddy:${CADDY_VERSION}-builder AS builder
ARG CADDY_DNS_MODULE=github.com/caddy-dns/cloudflare
RUN xcaddy build --with "${CADDY_DNS_MODULE}"

FROM docker.io/library/caddy:${CADDY_VERSION}
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
