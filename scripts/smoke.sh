#!/bin/sh
# Smoke test of the image and of the sign-in gate, without signing in:
#   1. eoscloud-mcp in the image offers only read-only tools (over stdio).
#   2. The local stack refuses requests without a token and advertises its
#      OAuth sign-in, and the tool settings in .env reach eoscloud-mcp.
#   3. Unsafe settings stop the container from starting.
# Needs a Docker engine with Compose 2.24 or newer, curl and jq. Uses port 8080
# on localhost. Exits 0 only when every check passes.
set -eu

cd "$(dirname "$0")/.."

IMAGE=eoscloud-mcp-remote:local
BASE_URL=http://localhost:8080
LOGIN_TOOLS=eos_login_start,eos_login_complete,eos_logout

INITIALIZE='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"0"}}}'
INITIALIZED='{"jsonrpc":"2.0","method":"notifications/initialized"}'
TOOLS_LIST='{"jsonrpc":"2.0","id":2,"method":"tools/list"}'

failures=0
container=
stack_up=

pass() {
    printf 'ok    %s\n' "$*"
}

fail() {
    printf 'FAIL  %s\n' "$*"
    failures=$((failures + 1))
}

section() {
    printf '\n== %s\n' "$*"
}

compose() {
    docker compose -f compose.yaml -f compose.local.yaml "$@"
}

cleanup() {
    if [ -n "$container" ]; then
        docker rm -f "$container" >/dev/null 2>&1 || true
    fi
    if [ -n "$stack_up" ]; then
        compose down >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp"
}

for tool in docker curl jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf 'smoke.sh: %s is required\n' "$tool" >&2
        exit 2
    fi
done
# Every request gives up after 10 seconds, so that an endpoint that accepts the
# connection but never answers cannot hold up the script. Defined after the
# check above, which has to find the program and not this function.
curl() {
    command curl --max-time 10 "$@"
}

if ! docker compose version >/dev/null 2>&1; then
    printf 'smoke.sh: the Docker Compose plugin is required\n' >&2
    exit 2
fi

tmp=$(mktemp -d)
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ ! -f .env ]; then
    cp .env.example .env
    printf 'smoke.sh: created .env from .env.example\n'
fi

section "Build"
compose build --quiet mcp
pass "built $IMAGE"

# --- Part 1: the tool list over stdio -----------------------------------------

# Sends initialize and tools/list to eoscloud-mcp in the image and prints the
# answer to tools/list. stdin stays open for a moment so that the answers
# arrive before the server exits. Arguments go to docker run.
tools_list() {
    { printf '%s\n' "$INITIALIZE" "$INITIALIZED" "$TOOLS_LIST"; sleep 3; } \
        | docker run --rm -i --entrypoint eoscloud-mcp "$@" "$IMAGE" 2>>"$tmp/stdio.err" \
        | jq -c 'select(.id == 2)'
}

section "Part 1: tool list over stdio"

restricted=$(tools_list -e EOS_MCP_READ_ONLY=1 -e EOS_MCP_DISABLED_TOOLS="$LOGIN_TOOLS")
n=$(printf '%s' "$restricted" | jq '.result.tools | length' 2>/dev/null || true)

if [ -z "$n" ] || [ "$n" = null ] || [ "$n" -eq 0 ]; then
    fail "no tool list from eoscloud-mcp; its stderr was:"
    sed 's/^/      /' "$tmp/stdio.err"
    n=0
else
    if printf '%s' "$restricted" | jq -e '[.result.tools[].name] | index("eos_whoami") and index("eos_compute_vm_list")' >/dev/null; then
        pass "eos_whoami and eos_compute_vm_list are offered"
    else
        fail "eos_whoami or eos_compute_vm_list is missing"
    fi

    not_read_only=$(printf '%s' "$restricted" | jq -r '[.result.tools[] | select(.annotations.readOnlyHint != true) | .name] | join(", ")')
    if [ -z "$not_read_only" ]; then
        pass "every tool has readOnlyHint true"
    else
        fail "tools without readOnlyHint true: $not_read_only"
    fi

    login=$(printf '%s' "$restricted" | jq -r '[.result.tools[].name | select(. == "eos_login_start" or . == "eos_login_complete" or . == "eos_logout")] | join(", ")')
    if [ -z "$login" ]; then
        pass "no login tools"
    else
        fail "login tools are offered: $login"
    fi

    if printf '%s' "$restricted" | jq -e '.result.nextCursor // "" | . == ""' >/dev/null; then
        pass "the tool list fits in one page"
    else
        fail "tools/list returned a nextCursor; this script must learn to follow it"
    fi
fi
printf 'info  restricted server offers %s tools (74 expected with eoscloud-mcp 0.21.1)\n' "$n"

unrestricted=$(tools_list)
all=$(printf '%s' "$unrestricted" | jq '.result.tools | length' 2>/dev/null || true)
printf 'info  unrestricted server offers %s tools (171 expected with eoscloud-mcp 0.21.1)\n' "${all:-no answer, so an unknown number of}"

# --- Part 2: the sign-in gate ---------------------------------------------------

section "Part 2: sign-in gate"

stack_up=1
if ! compose up --build --detach; then
    fail "docker compose up failed"
fi

# The deadline is measured on the clock, so that slow answers count against it.
start=$(date +%s)
code=
while :; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/healthz" || true)
    i=$(($(date +%s) - start))
    [ "$code" = 200 ] && break
    [ "$i" -ge 90 ] && break
    sleep 1
done

if [ "$code" != 200 ]; then
    fail "GET /healthz did not return 200 within 90 seconds (last status: $code); container log:"
    compose logs --no-color --tail 20 mcp 2>&1 | sed 's/^/      /'
else
    pass "GET /healthz returned 200 after about $i seconds"

    code=$(curl -s -o /dev/null -D "$tmp/mcp.headers" -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' -d "$INITIALIZE" "$BASE_URL/mcp" || true)
    if [ "$code" = 401 ]; then
        pass "POST /mcp without a token returned 401"
    else
        fail "POST /mcp without a token returned $code, not 401"
    fi
    if grep -qi '^www-authenticate:.*resource_metadata=' "$tmp/mcp.headers"; then
        pass "WWW-Authenticate names the resource metadata"
    else
        fail "WWW-Authenticate has no resource_metadata"
    fi

    code=$(curl -s -o "$tmp/prm.json" -w '%{http_code}' "$BASE_URL/.well-known/oauth-protected-resource" || true)
    if [ "$code" = 200 ] && jq -e 'has("authorization_servers")' "$tmp/prm.json" >/dev/null 2>&1; then
        pass "/.well-known/oauth-protected-resource lists authorization_servers"
    else
        fail "/.well-known/oauth-protected-resource returned $code without authorization_servers"
    fi

    code=$(curl -s -o "$tmp/as.json" -w '%{http_code}' "$BASE_URL/.well-known/oauth-authorization-server" || true)
    if [ "$code" = 200 ] \
        && jq -e '(.registration_endpoint // "") != "" and ((.code_challenge_methods_supported // []) | index("S256"))' "$tmp/as.json" >/dev/null 2>&1; then
        pass "/.well-known/oauth-authorization-server offers registration and S256"
    else
        fail "/.well-known/oauth-authorization-server returned $code without registration_endpoint or S256"
    fi

    compose logs --no-color mcp >"$tmp/stack.log" 2>&1 || true
    m=$(sed -n 's/.*tools removed by .*(\([0-9][0-9]*\) remaining)[[:space:]]*$/\1/p' "$tmp/stack.log" | tail -n 1)
    if [ -n "$m" ] && [ "$m" -ge 1 ] && [ "$m" -le "$n" ]; then
        pass "the log shows $m tools remaining, so the settings in .env reached eoscloud-mcp"
    else
        fail "the log has no line ending in '(M remaining)' with M between 1 and $n"
    fi
fi

compose down >/dev/null 2>&1 || fail "docker compose down failed"
stack_up=

# --- Part 3: the start-up checks -----------------------------------------------

# Starts the image detached with the given docker run arguments and passes when
# the container exits non-zero within 20 seconds.
expect_refusal() {
    description=$1
    shift
    container=eoscloud-mcp-smoke-$$
    docker rm -f "$container" >/dev/null 2>&1 || true
    docker run -d --name "$container" "$@" "$IMAGE" >/dev/null

    i=0
    status=
    while [ "$i" -lt 20 ]; do
        status=$(docker inspect -f '{{.State.Status}}' "$container")
        case "$status" in exited | dead) break ;; esac
        sleep 1
        i=$((i + 1))
    done
    exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$container")
    message=$(docker logs "$container" 2>&1 | tail -n 1)
    docker rm -f "$container" >/dev/null 2>&1 || true
    container=

    case "$status" in
        exited | dead)
            if [ "$exit_code" -ne 0 ]; then
                pass "$description: refused with exit status $exit_code ($message)"
            else
                fail "$description: exited with status 0"
            fi
            ;;
        *)
            fail "$description: still $status after 20 seconds"
            ;;
    esac
}

section "Part 3: start-up checks"

expect_refusal "no sign-in configured" \
    -e EXTERNAL_URL=http://localhost:8080 -e EOS_MCP_READ_ONLY=1
expect_refusal "GitHub sign-in without an allow-list" \
    -e EXTERNAL_URL=http://localhost:8080 -e EOS_MCP_READ_ONLY=1 \
    -e GITHUB_CLIENT_ID=x -e GITHUB_CLIENT_SECRET=y
expect_refusal "read-only mode missing" \
    -e EXTERNAL_URL=http://localhost:8080 -e PASSWORD=local-test

# --- Result -------------------------------------------------------------------

printf '\n'
if [ "$failures" -eq 0 ]; then
    printf 'smoke.sh: all checks passed\n'
else
    printf 'smoke.sh: %s check(s) failed\n' "$failures"
    exit 1
fi
