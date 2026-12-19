#!/bin/sh
# Entrypoint of the image: checks the configuration, then runs mcp-auth-proxy
# with eoscloud-mcp as its stdio command, as uid 10001 (started as root, it
# first drops to that user, see 0.). Both programs read their settings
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

# True when a value has something besides commas and white space.
has_entry() {
    [ -n "$(printf '%s' "$1" | tr -d ', \t\r\n')" ]
}

# Flags would bypass the checks below, so the configuration has to come from
# the environment.
if [ "$#" -gt 0 ]; then
    fail "arguments are not accepted; configure the endpoint through environment variables (see .env.example)"
fi

# 0. Railway mounts its volumes as root, so there the container has to start
#    as root (RAILWAY_RUN_UID=0, docs/railway.md) for the mcp user to be able
#    to write to /data. Started as root, this script only hands the files on
#    the volume to the mcp user and starts again as that user, without
#    supplementary groups and with no_new_privs, so that nothing it starts can
#    become root again. The checks below, the proxy and eoscloud-mcp run as
#    uid 10001, as in the image.
#    Root changes one directory only: the volume, at the path Railway names in
#    RAILWAY_VOLUME_MOUNT_PATH (or /data elsewhere), and only when DATA_PATH is
#    that directory and something is mounted there. -xdev keeps find on the
#    volume and chown -h changes links themselves, so no file outside the
#    volume changes owner. Anything else is left to the checks below.
uid=$(id -u)
if [ "$uid" = 0 ]; then
    volume=$(realpath -m -- "${RAILWAY_VOLUME_MOUNT_PATH:-/data}")
    if [ -n "${DATA_PATH:-}" ] && [ "$volume" != / ] \
        && [ "$(realpath -m -- "$DATA_PATH")" = "$volume" ] \
        && mountpoint -q -- "$volume"; then
        find "$volume" -xdev -exec chown -h 10001:10001 -- {} +
        chmod 0700 -- "$volume"
    fi
    exec setpriv --reuid=10001 --regid=10001 --clear-groups --no-new-privs -- "$0"
fi

# 1. Some sign-in must be configured. mcp-auth-proxy turns GitHub sign-in on
#    only when both the client ID and its secret are set.
if { [ -n "${GITHUB_CLIENT_ID:-}" ] && [ -z "${GITHUB_CLIENT_SECRET:-}" ]; } \
    || { [ -z "${GITHUB_CLIENT_ID:-}" ] && [ -n "${GITHUB_CLIENT_SECRET:-}" ]; }; then
    fail "only one of GITHUB_CLIENT_ID and GITHUB_CLIENT_SECRET is set; GitHub sign-in needs both"
fi
if ! has_entry "${PASSWORD:-}" && ! has_entry "${PASSWORD_HASH:-}" && [ -z "${GITHUB_CLIENT_ID:-}" ]; then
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

# 5. The endpoint acts as one eos cloud identity: Client Credentials. Without
#    them eoscloud-mcp waits for a device-flow login that nobody can complete.
if [ -z "${EOS_CLIENT_ID:-}" ] || [ -z "${EOS_CLIENT_SECRET:-}" ]; then
    fail "EOS_CLIENT_ID and EOS_CLIENT_SECRET must both be set; the endpoint signs in to eos cloud with Client Credentials"
fi

# 6. The login tools would let anyone who signs in attach another eos cloud
#    identity to the shared endpoint. A tool is offered unless a pattern in
#    EOS_MCP_DISABLED_TOOLS matches it, or EOS_MCP_ENABLED_TOOLS is set and no
#    pattern in it matches. Shell patterns stand in for Go's path.Match here.
#    They agree on names, * and ?, and differ on [...], \ and on blanks inside
#    a pattern, so the lists may hold nothing else.
tab=$(printf '\t')
check_tool_list() {
    case "$2" in
        *[!A-Za-z0-9_*?,\ "$tab"]*)
            fail "$1 may only hold tool names and the wildcards * and ?, separated by commas"
            ;;
    esac
    set -f
    old_ifs=$IFS
    IFS=,
    for pattern in $2; do
        pattern=$(printf '%s' "$pattern" | sed "s/^[ $tab]*//; s/[ $tab]*\$//")
        case "$pattern" in
            *[\ "$tab"]*) fail "$1 has a blank inside the pattern '$pattern'" ;;
        esac
    done
    IFS=$old_ifs
    set +f
}
check_tool_list EOS_MCP_ENABLED_TOOLS "${EOS_MCP_ENABLED_TOOLS:-}"
check_tool_list EOS_MCP_DISABLED_TOOLS "${EOS_MCP_DISABLED_TOOLS:-}"

offered() {
    tool=$1
    set -f
    old_ifs=$IFS
    IFS=,
    for pattern in ${EOS_MCP_DISABLED_TOOLS:-}; do
        pattern=$(printf '%s' "$pattern" | tr -d " $tab")
        # shellcheck disable=SC2254
        case "$tool" in $pattern) IFS=$old_ifs; set +f; return 1 ;; esac
    done
    found=1
    if has_entry "${EOS_MCP_ENABLED_TOOLS:-}"; then
        found=
        for pattern in $EOS_MCP_ENABLED_TOOLS; do
            pattern=$(printf '%s' "$pattern" | tr -d " $tab")
            # shellcheck disable=SC2254
            case "$tool" in $pattern) found=1 ;; esac
        done
    fi
    IFS=$old_ifs
    set +f
    [ -n "$found" ]
}
for tool in eos_login_start eos_login_complete eos_logout; do
    if offered "$tool"; then
        fail "$tool would be offered; add eos_login_start,eos_login_complete,eos_logout to EOS_MCP_DISABLED_TOOLS"
    fi
done

# 7. Anywhere but on localhost, a password is one shared secret on a sign-in
#    page without a lockout, so it has to be long. The address is compared in
#    lower case.
external_url=$(printf '%s' "${EXTERNAL_URL:-}" | tr '[:upper:]' '[:lower:]')
local_only=
# Only a port and a path may follow the host, on one line.
case "$external_url" in
    http://localhost*) rest=${external_url#http://localhost} ;;
    http://127.0.0.1*) rest=${external_url#http://127.0.0.1} ;;
    *) rest=not-local ;;
esac
case "$rest" in
    *"
"*) ;;
    *)
        if printf '%s\n' "$rest" | grep -Eq '^(:[0-9]+)?(/[^@]*)?$'; then
            local_only=1
        fi
        ;;
esac
case "$local_only" in
    1) ;;
    *)
        if [ -n "${PASSWORD:-}" ] && [ "${#PASSWORD}" -lt 20 ]; then
            fail "PASSWORD is shorter than 20 characters on an address other than localhost; use GitHub sign-in, or a long random password"
        fi
        if [ -n "${PASSWORD:-}" ] || [ -n "${PASSWORD_HASH:-}" ]; then
            warn "password sign-in is on for an address other than localhost; the proxy has no lockout against repeated guesses"
        fi
        ;;
esac

# 8. On Railway (docs/railway.md), which sets RAILWAY_ENVIRONMENT_ID. Railway
#    serves HTTPS itself, sends its deploy health check to the port in PORT,
#    and reaches the container from outside on the domain's port, which the
#    guide sets to the same number.
if [ -n "${RAILWAY_ENVIRONMENT_ID:-}" ]; then
    # Read the way mcp-auth-proxy reads it: true in any case, or 1.
    case "$(printf '%s' "${NO_AUTO_TLS:-}" | tr '[:upper:]' '[:lower:]')" in
        true | 1) ;;
        *) fail "on Railway, set NO_AUTO_TLS=true: Railway serves HTTPS itself, and the proxy must not order a certificate" ;;
    esac
    case "$external_url" in
        https://?*) ;;
        *) fail "on Railway, EXTERNAL_URL must be the https:// address of the service's Railway or custom domain" ;;
    esac
    # With certificate files the proxy serves TLS although NO_AUTO_TLS is set.
    if [ -n "${TLS_CERT_FILE:-}" ] || [ -n "${TLS_KEY_FILE:-}" ]; then
        fail "on Railway, leave TLS_CERT_FILE and TLS_KEY_FILE unset: Railway serves HTTPS itself"
    fi
    case "${PORT:-}" in
        [1-9] | [1-9][0-9] | [1-9][0-9][0-9] | [1-9][0-9][0-9][0-9] | [1-9][0-9][0-9][0-9][0-9]) ;;
        *) PORT=0 ;;
    esac
    if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
        fail "on Railway, PORT must be the port the proxy listens on, from 1 to 65535, for example PORT=8080"
    fi
    if [ -z "${LISTEN:-}" ]; then
        LISTEN=:$PORT
        export LISTEN
    fi
    # Railway's edge reaches the container from outside, so not on loopback.
    case "$LISTEN" in
        ":$PORT" | "0.0.0.0:$PORT" | "[::]:$PORT") ;;
        *) fail "on Railway, LISTEN ($LISTEN) must be :$PORT, on every address and on the port in PORT that Railway sends health checks to; leave LISTEN unset" ;;
    esac
    if [ -z "${RAILWAY_VOLUME_MOUNT_PATH:-}" ]; then
        warn "no Railway volume: every deployment starts with new keys and an empty token store, so everybody has to connect again; mount a volume at /data"
    elif [ -z "${DATA_PATH:-}" ] \
        || [ "$(realpath -m -- "$RAILWAY_VOLUME_MOUNT_PATH")" != "$(realpath -m -- "$DATA_PATH")" ]; then
        fail "the Railway volume is mounted at $RAILWAY_VOLUME_MOUNT_PATH, but the proxy keeps its keys and sign-ins in DATA_PATH ('${DATA_PATH:-}'); mount the volume at /data"
    fi
fi

# 9. The proxy keeps its signing key and the tokens it issued in DATA_PATH.
if [ -n "${DATA_PATH:-}" ] && [ -d "$DATA_PATH" ] \
    && { ! [ -w "$DATA_PATH" ] || ! [ -x "$DATA_PATH" ]; }; then
    fail "uid $(id -u) cannot write to DATA_PATH ($DATA_PATH); on Railway, set RAILWAY_RUN_UID=0 (docs/railway.md); with Docker, the volume must belong to uid 10001"
fi

exec mcp-auth-proxy -- eoscloud-mcp
