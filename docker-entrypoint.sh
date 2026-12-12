#!/bin/sh
# Entrypoint of the image: checks the configuration, then runs mcp-auth-proxy
# with eoscloud-mcp as its stdio command. Both programs read their settings
# from the environment (see .env.example), and the proxy hands its own
# environment on to eoscloud-mcp.
set -eu

fail() {
    printf 'docker-entrypoint: refusing to start: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'docker-entrypoint: warning: %s\n' "$*" >&2
}

# True when a list has an entry, that is something besides commas and spaces.
has_entry() {
    [ -n "$(printf '%s' "$1" | tr -d ', \t\r\n')" ]
}

# Flags would bypass the checks below, so the configuration has to come from
# the environment.
if [ "$#" -gt 0 ]; then
    fail "arguments are not accepted; configure the endpoint through environment variables (see .env.example)"
fi

# 1. Some sign-in must be configured. mcp-auth-proxy counts a non-empty value
#    as set.
if [ -z "${PASSWORD:-}" ] && [ -z "${PASSWORD_HASH:-}" ] && [ -z "${GITHUB_CLIENT_ID:-}" ]; then
    fail "no sign-in is configured; set GITHUB_CLIENT_ID, GITHUB_CLIENT_SECRET and GITHUB_ALLOWED_USERS (or PASSWORD for a local run)"
fi

# 2. With GitHub sign-in and an empty allow-list, mcp-auth-proxy lets every
#    GitHub account in.
if [ -n "${GITHUB_CLIENT_ID:-}" ] \
    && ! has_entry "${GITHUB_ALLOWED_USERS:-}" \
    && ! has_entry "${GITHUB_ALLOWED_ORGS:-}"; then
    fail "GITHUB_CLIENT_ID is set but GITHUB_ALLOWED_USERS is empty, which would let every GitHub account sign in; list the allowed GitHub usernames"
fi

# 3. How the Google and OIDC allow-lists behave has not been checked for this
#    setup.
if [ -n "${GOOGLE_CLIENT_ID:-}" ] || [ -n "${OIDC_CLIENT_ID:-}" ]; then
    fail "Google and OIDC sign-in are not supported by this image; use GitHub sign-in"
fi

# 4. Read-only mode, parsed the way eoscloud-mcp parses it: trimmed, any case,
#    one of 1, true or yes.
read_only=$(printf '%s' "${EOS_MCP_READ_ONLY:-}" \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' \
    | tr '[:upper:]' '[:lower:]')
case "$read_only" in
    1 | true | yes) ;;
    *)
        if [ "${ALLOW_WRITE_TOOLS:-}" != 1 ]; then
            fail "EOS_MCP_READ_ONLY is not set to 1, so tools that change eos cloud resources would be offered; set EOS_MCP_READ_ONLY=1 (or ALLOW_WRITE_TOOLS=1 on purpose)"
        fi
        warn "EOS_MCP_READ_ONLY is off and ALLOW_WRITE_TOOLS=1: tools that change eos cloud resources are offered"
        ;;
esac

case "${EXTERNAL_URL:-}" in
    https://*)
        if [ -n "${PASSWORD:-}" ] || [ -n "${PASSWORD_HASH:-}" ]; then
            warn "password sign-in is on for a public address; the proxy has no lockout against repeated guesses"
        fi
        ;;
esac

exec mcp-auth-proxy -- eoscloud-mcp
