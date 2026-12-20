# syntax=docker/dockerfile:1

# One image with mcp-auth-proxy and eoscloud-mcp. The proxy starts
# eoscloud-mcp as its stdio command and serves it at /mcp behind an OAuth
# sign-in. When you change a version, update the section "Versions" in
# docs/reference.md too.
#
# It builds the same with Docker (BuildKit) and with Podman (buildah): image
# names are written out in full, every RUN sets -eux itself (buildah's default
# OCI format leaves out SHELL), and no instruction needs a newer builder.
ARG MCP_AUTH_PROXY_VERSION=2.11.1
# The digest of the image index behind the tag above; a tag can be moved, a
# digest cannot. Update both together. The build pulls by the digest alone,
# as Docker does with a reference that has both, so the version is a record,
# kept in the image's labels.
ARG MCP_AUTH_PROXY_DIGEST=sha256:2939ee28e7f71e096c4bd4795bcd9449c865dad9b8e7b1ec5f528c364af20265
ARG EOSCLOUD_MCP_VERSION=0.21.1
# The fingerprint of the key that signs eos cloud's apt repository. The key
# comes from the same host as the packages, so the build checks it against
# this value instead of trusting whatever that host serves.
ARG EOSCLOUD_APT_KEY_FINGERPRINT=1D393D4408F6FFE5FDA9D7320FB2C77F8EE487A7

# mcp-auth-proxy is a static Go binary; only the binary is taken from the
# official image (Debian 12, root, Node.js and Python are left behind).
FROM ghcr.io/sigbit/mcp-auth-proxy@${MCP_AUTH_PROXY_DIGEST} AS proxy

# The signing key of eos cloud's apt repository, checked and dearmored in its
# own stage so that curl and gpg stay out of the final image.
FROM docker.io/library/debian:trixie-slim AS apt-key
ARG EOSCLOUD_APT_KEY_FINGERPRINT
# hadolint ignore=DL3008
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl gpg; \
    rm -rf /var/lib/apt/lists/*
RUN set -eux; \
    curl -fsSL -o /tmp/eos.asc https://apt.eoscloud.io/eos.asc; \
    gpg --show-keys --with-colons /tmp/eos.asc > /tmp/eos.keys; \
    keys=$(grep -c '^pub:' /tmp/eos.keys || true); \
    fpr=$(awk -F: '/^fpr:/ { print $10; exit }' /tmp/eos.keys); \
    if [ "$keys" != 1 ] || [ "$fpr" != "$EOSCLOUD_APT_KEY_FINGERPRINT" ]; then \
        echo "eos cloud's apt key changed: $keys key(s), first fingerprint $fpr" >&2; \
        exit 1; \
    fi; \
    gpg --dearmor -o /eoscloud.gpg /tmp/eos.asc

FROM docker.io/library/debian:trixie-slim
ARG EOSCLOUD_MCP_VERSION
ARG MCP_AUTH_PROXY_VERSION

# eoscloud-mcp from eos cloud's signed apt repository, which supports Debian 13
# ("trixie") only. The package holds the static binary /usr/bin/eoscloud-mcp;
# package downloads are redirected to GitHub release files.
COPY --from=apt-key /eoscloud.gpg /etc/apt/keyrings/eoscloud.gpg
# ca-certificates is left unpinned on purpose: it should be the newest one.
# hadolint ignore=DL3008
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates; \
    echo "deb [signed-by=/etc/apt/keyrings/eoscloud.gpg] https://apt.eoscloud.io/eoscloud-mcp trixie main" \
        > /etc/apt/sources.list.d/eoscloud-mcp.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends "eoscloud-mcp=${EOSCLOUD_MCP_VERSION}"; \
    rm -rf /var/lib/apt/lists/*

COPY --from=proxy /usr/local/bin/mcp-auth-proxy /usr/local/bin/mcp-auth-proxy
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

# A non-root user. eoscloud-mcp needs $HOME (or $XDG_CONFIG_HOME) to be set.
# /data holds the proxy's certificates, token store and signing keys; it needs
# persistent storage, which compose.yaml mounts there. The Dockerfile does not
# declare it as a mount point, because Railway refuses to build a Dockerfile
# that does (docs/design.md, "On Railway"); CI checks that it stays that way.
# The entrypoint's mode is set here rather than with COPY --chmod, so that it
# does not depend on the builder's version.
RUN set -eux; \
    chmod 0755 /usr/local/bin/docker-entrypoint.sh; \
    groupadd --gid 10001 mcp; \
    useradd --uid 10001 --gid mcp --create-home --home-dir /home/mcp \
        --shell /usr/sbin/nologin mcp; \
    install -d -o mcp -g mcp -m 0700 /data

LABEL org.opencontainers.image.title="eoscloud-mcp-remote" \
      org.opencontainers.image.description="eoscloud-mcp ${EOSCLOUD_MCP_VERSION} behind mcp-auth-proxy ${MCP_AUTH_PROXY_VERSION}"

ENV HOME=/home/mcp \
    DATA_PATH=/data
# Started as root anyway (on Railway), the entrypoint hands /data to this user
# and drops to it with setpriv from util-linux, which the base image has.
USER 10001:10001
WORKDIR /home/mcp

# The proxy listens on 80 (HTTP) and 443 (TLS). Docker lets a non-root user
# bind them inside the container's own network namespace; Podman does not, so
# compose.yaml lowers net.ipv4.ip_unprivileged_port_start for the container.
EXPOSE 80 443

# mcp-auth-proxy shuts down cleanly on SIGINT only.
STOPSIGNAL SIGINT

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
