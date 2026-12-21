# The fleet's shared Cloudflare tunnel image (standards:tunnel, PLAT-107):
# one build, one sum check, one entrypoint, for every Linode site. CI builds
# it for amd64 and arm64 and a release tag pushes it to
# ghcr.io/maloriedelilah/tunnel. Sites name it by version and digest.
#
# Pinned on purpose: a floating download resolves to whatever exists the moment a
# layer is built, and two boxes built weeks apart then run different
# binaries with no diff to show for it.
#
# The binary is checked against a pinned sha256 (AC-7). These are the values
# Cloudflare publishes in the release notes for this version. To upgrade,
# change the version and both sums together, from the new release's notes.
# 2026.10.7: 2026.10.2 is the first release that rejects the compromised
# eMudhra intermediates (SEC-2); both sums were also checked against the
# downloaded binaries.
# 2026.11.1 (Nov 23): VULN-170057, Go 1.27.4 (CVE-2026-97054) and
# OpenTelemetry v1.47.0 (VULN-187395; 2026.11.0 bundles v1.45.0); sums
# checked against the downloaded binaries, as on Confluence CO-114.
# 2026.11.2 (Nov 30, PLAT-102): x/net 0.62.0 and x/crypto 0.59.0 (Low), the
# fleet's version from today; both sums checked against the downloaded binaries.
# 2026.12.0 (Dec 7, PLAT-116): GO-2026-6940 (gobwas/ws, unbounded allocation from
# a peer's frame length) and gorilla/websocket's mask PRNG; both sums are the
# release notes', re-hashed from the downloaded binaries.
# 2026.12.2 (Dec 21): Go 1.27.5 (CVE-2026-97044, -97047 to -97050, -97053).
# It needs TLS 1.3 to Cloudflare's edge and bootstraps before it connects;
# both sums are the release notes', re-hashed from the downloaded binaries.
FROM alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
ARG CLOUDFLARED_VERSION=2026.12.2
ARG CLOUDFLARED_SHA256_AMD64=758796d8fdea3c095a6899865e50a7a80b99d12d63a6e0e881ac14dcb1da51c2
ARG CLOUDFLARED_SHA256_ARM64=4dcab96c353485a9b7f3919c2762f2875560553469460c821a696b6f16e2d947
ARG TARGETARCH=amd64
LABEL org.opencontainers.image.source="https://github.com/maloriedelilah/authortools-tunnel" \
      org.opencontainers.image.description="Author Tools' shared Cloudflare tunnel connector (standards:tunnel)" \
      org.opencontainers.image.licenses="NONE"
RUN set -eu; \
    apk add --no-cache curl jq ca-certificates; \
    case "$TARGETARCH" in \
      amd64) sum="$CLOUDFLARED_SHA256_AMD64" ;; \
      arm64) sum="$CLOUDFLARED_SHA256_ARM64" ;; \
      *) echo "no pinned sha256 for $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    curl -fL "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-${TARGETARCH}" \
      -o /usr/local/bin/cloudflared; \
    echo "${sum}  /usr/local/bin/cloudflared" | sha256sum -c -; \
    chmod +x /usr/local/bin/cloudflared

COPY entrypoint.sh healthcheck.sh /
# Strip CR: this repo is edited on Windows, and a CRLF shebang fails with the
# uniquely unhelpful "no such file or directory".
RUN sed -i 's/\r$//' /entrypoint.sh /healthcheck.sh && chmod +x /entrypoint.sh /healthcheck.sh

# Runs unprivileged (KS-31): uid 10001, no home. The compose file adds
# read_only, a tmpfs for /run and /tmp, and drops every capability; the API
# token comes in as a compose secret this uid can read, never as env
# (compose.example.yml).
USER 10001:10001

# Asks cloudflared itself whether it is connected; `docker compose ps` shows
# the answer. start-period covers provisioning and the first dial-out.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 CMD /healthcheck.sh
ENTRYPOINT ["/entrypoint.sh"]
