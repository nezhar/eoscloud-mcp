#!/bin/sh
# Checks a deployed endpoint from any machine, without signing in:
#   sh scripts/check-endpoint.sh https://HOST
# It checks what Claude and other MCP clients need before a sign-in starts: a
# trusted certificate, the health check, the redirect from http://, a 401 with
# the OAuth hints for requests without a valid token, and OAuth metadata that
# uses the public address throughout. It signs in nowhere and changes nothing
# on the server. Needs curl and jq; with openssl it also checks the
# certificate's expiry date. http://localhost and http://127.0.0.1 addresses
# are accepted for local runs, without the TLS checks. Exits 0 only when every
# check passes.
set -eu

INITIALIZE='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"check-endpoint","version":"0"}}}'

failures=0

pass() {
    printf 'ok    %s\n' "$*"
}

fail() {
    printf 'FAIL  %s\n' "$*"
    failures=$((failures + 1))
}

info() {
    printf 'info  %s\n' "$*"
}

usage() {
    printf 'usage: sh scripts/check-endpoint.sh https://HOST\n' >&2
    exit 2
}

[ "$#" -eq 1 ] || usage
base=${1%/}

case "$base" in
    https://*)
        tls=1
        hostport=${base#https://}
        ;;
    http://localhost | http://localhost:* | http://127.0.0.1 | http://127.0.0.1:*)
        tls=
        hostport=${base#http://}
        ;;
    *)
        printf 'check-endpoint.sh: the address must start with https:// (http:// only for localhost)\n' >&2
        usage
        ;;
esac
case "$hostport" in
    */* | *'?'* | *'#'* | '')
        printf 'check-endpoint.sh: give the address without a path, for example https://mcp.example.com\n' >&2
        usage
        ;;
esac
host=${hostport%%:*}
port=
case "$hostport" in *:*) port=${hostport#*:} ;; esac

for tool in curl jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf 'check-endpoint.sh: %s is required\n' "$tool" >&2
        exit 2
    fi
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Runs curl with a time limit and prints the HTTP status. curl's error message,
# if any, ends up in $tmp/curl.err. Arguments go to curl.
status() {
    curl -sS --max-time 20 -w '%{http_code}' "$@" 2>"$tmp/curl.err" || true
}

curl_error() {
    sed -n '1s/^curl: ([0-9]*) //p' "$tmp/curl.err"
}

# The start of a response body, on one line.
excerpt() {
    head -c 200 "$1" 2>/dev/null | tr -s '\r\n\t' '   ' || true
}

printf '== %s\n' "$base"

# --- Certificate and health check ---------------------------------------------

code=$(status -o "$tmp/healthz" "$base/healthz")
if [ "$code" = 200 ] && jq -e '.status == "ok"' "$tmp/healthz" >/dev/null 2>&1; then
    pass "GET /healthz returned {\"status\":\"ok\"}${tls:+ over a trusted certificate}"
elif [ "$code" = 000 ]; then
    # Every later check would fail the same way.
    fail "GET /healthz got no answer: $(curl_error)"
    printf '\ncheck-endpoint.sh: stopped, because %s does not answer\n' "$base"
    exit 1
elif [ "$code" = 502 ] || [ "$code" = 503 ] || [ "$code" = 504 ]; then
    fail "GET /healthz returned $code: the front end (nginx, or Railway's edge) answers, but the endpoint behind it does not"
    printf '\ncheck-endpoint.sh: stopped; on the server, check docker compose ps and curl -s http://127.0.0.1:8180/healthz (or the port in LOCAL_PORT); on Railway, check railway logs\n'
    exit 1
else
    fail "GET /healthz returned $code: $(excerpt "$tmp/healthz")"
fi

# Writes the certificate that $host presents to $tmp/cert.pem. Gives up after
# 20 seconds, because openssl s_client has no time limit of its own over TCP.
fetch_certificate() {
    openssl s_client -connect "$host:${port:-443}" -servername "$host" </dev/null >"$tmp/s_client.out" 2>/dev/null &
    probe=$!
    waited=0
    while kill -0 "$probe" 2>/dev/null; do
        if [ "$waited" -ge 20 ]; then
            kill "$probe" 2>/dev/null || true
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    wait "$probe" 2>/dev/null || true
    openssl x509 -in "$tmp/s_client.out" -out "$tmp/cert.pem" 2>/dev/null
}

if [ -n "$tls" ]; then
    if command -v openssl >/dev/null 2>&1 && fetch_certificate; then
        until=$(openssl x509 -in "$tmp/cert.pem" -noout -enddate | sed 's/^notAfter=//')
        if openssl x509 -in "$tmp/cert.pem" -noout -checkend $((14 * 86400)) >/dev/null; then
            pass "the certificate is valid for at least 14 more days (until $until)"
        else
            fail "the certificate expires within 14 days (on $until); see \"Certificates\" in docs/operations.md"
        fi
    else
        info "the certificate's expiry date was not checked (no openssl, or no direct TLS connection to $host:${port:-443} within 20 seconds)"
    fi

    if [ -z "$port" ]; then
        code=$(status -o /dev/null -D "$tmp/http.headers" "http://$host/healthz")
        location=$(sed -n 's/^[Ll]ocation:[[:space:]]*\([^[:space:]]*\).*$/\1/p' "$tmp/http.headers" 2>/dev/null || true)
        case "$code" in
            301 | 302 | 307 | 308)
                if [ "$location" = "$base/healthz" ]; then
                    pass "http://$host/ redirects to https://"
                else
                    fail "http://$host/ redirects to $location instead of $base/healthz"
                fi
                ;;
            000) fail "http://$host/ got no answer: $(curl_error); port 80 must be open" ;;
            *) fail "http://$host/healthz returned $code instead of a redirect to https://" ;;
        esac
    else
        info "the redirect from http:// was not checked, because the address has a port"
    fi
fi

# --- The sign-in gate ---------------------------------------------------------

code=$(status -o /dev/null -D "$tmp/mcp.headers" -X POST \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d "$INITIALIZE" "$base/mcp")
if [ "$code" = 401 ]; then
    pass "POST /mcp without a token returned 401"
else
    fail "POST /mcp without a token returned $code, not 401"
fi

metadata_url=$(sed -n 's/^[Ww][Ww][Ww]-[Aa]uthenticate:.*resource_metadata="\([^"]*\)".*$/\1/p' "$tmp/mcp.headers" 2>/dev/null | head -n 1)
case "$metadata_url" in
    "$base"/*) pass "WWW-Authenticate points to the resource metadata at $metadata_url" ;;
    '')
        fail "WWW-Authenticate has no resource_metadata, so clients cannot find the sign-in"
        metadata_url=$base/.well-known/oauth-protected-resource/mcp
        ;;
    *)
        fail "WWW-Authenticate points to $metadata_url, which is not under $base; check EXTERNAL_URL in .env"
        # Only addresses under $base are fetched.
        metadata_url=$base/.well-known/oauth-protected-resource/mcp
        ;;
esac

code=$(status -o /dev/null -X POST -H 'Authorization: Bearer not-a-token' \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d "$INITIALIZE" "$base/mcp")
if [ "$code" = 401 ]; then
    pass "POST /mcp with an invalid token returned 401"
else
    fail "POST /mcp with an invalid token returned $code, not 401"
fi

code=$(status -o /dev/null -H 'Accept: text/event-stream' "$base/mcp")
if [ "$code" = 401 ]; then
    pass "GET /mcp without a token returned 401"
else
    fail "GET /mcp without a token returned $code, not 401"
fi

# --- OAuth metadata -----------------------------------------------------------

# A jq filter: true when every entry of the array it gets is the base address,
# with or without a final slash, or a URL below it. $b is a jq variable.
# shellcheck disable=SC2016
under_base='all(type == "string" and (rtrimstr("/") == $b or startswith($b + "/")))'

code=$(status -o "$tmp/prm.json" "$metadata_url")
if [ "$code" = 200 ] \
    && jq -e --arg b "$base" "[.resource] + .authorization_servers | length > 1 and $under_base" "$tmp/prm.json" >/dev/null 2>&1; then
    pass "the resource metadata names $base as resource and authorization server"
else
    fail "the resource metadata ($code) is missing, or names an address outside $base: $(excerpt "$tmp/prm.json")"
fi

code=$(status -o "$tmp/as.json" "$base/.well-known/oauth-authorization-server")
if [ "$code" != 200 ] || ! jq -e . "$tmp/as.json" >/dev/null 2>&1; then
    fail "/.well-known/oauth-authorization-server returned $code without JSON"
else
    if jq -e --arg b "$base" "[.issuer, .authorization_endpoint, .token_endpoint, .registration_endpoint] | $under_base" "$tmp/as.json" >/dev/null; then
        pass "the authorization server's issuer and endpoints are all under $base"
    else
        fail "an authorization server URL is missing or outside $base: $(jq -c '{issuer, authorization_endpoint, token_endpoint, registration_endpoint}' "$tmp/as.json")"
    fi
    if jq -e '(.code_challenge_methods_supported // []) | index("S256")' "$tmp/as.json" >/dev/null; then
        pass "the authorization server supports PKCE with S256"
    else
        fail "the authorization server does not list S256 in code_challenge_methods_supported"
    fi
    if jq -e '(.grant_types_supported // ["authorization_code"]) | index("authorization_code")' "$tmp/as.json" >/dev/null; then
        pass "the authorization server offers the authorization code grant"
    else
        fail "the authorization server does not offer the authorization code grant"
    fi
fi

# --- Result -------------------------------------------------------------------

printf '\n'
if [ "$failures" -eq 0 ]; then
    printf 'check-endpoint.sh: all checks passed\n'
else
    printf 'check-endpoint.sh: %s check(s) failed\n' "$failures"
    exit 1
fi
