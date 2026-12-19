#!/bin/sh
# Smoke test of the image and of the sign-in gate, without signing in:
#   1. eoscloud-mcp in the image offers only read-only tools (over stdio).
#   2. The local stack refuses requests without a token and advertises its
#      OAuth sign-in, and the tool settings in .env reach eoscloud-mcp.
#   3. A complete configuration starts, and each unsafe setting stops the
#      container from starting.
#   4. With compose.nginx.yaml the endpoint serves plain HTTP on 127.0.0.1 only
#      and still hands out its https:// address.
#   5. As on Railway: started as root with a data directory that belongs to
#      root, it runs as uid 10001 and answers Railway's health check on PORT;
#      each Railway setting that would not work stops it from starting.
# Needs Docker or Podman, Docker Compose 2.24 or newer (with Podman, as the
# provider of podman compose), curl and jq. Uses Docker where both engines are
# installed; CONTAINER_ENGINE=podman picks Podman. Uses port 8080 on localhost.
# Exits 0 only when every check passes.
#
# It reads no secret: its containers get the EOS_MCP_* lines of .env (or of
# .env.example) and placeholder credentials. They run in a Compose project of
# their own, from an image tag of their own, so a run on the server leaves the
# endpoint there alone.
set -eu

cd "$(dirname "$0")/.."

# The container engine: docker, or podman where docker is not installed.
engine=${CONTAINER_ENGINE:-}
if [ -z "$engine" ]; then
    if command -v docker >/dev/null 2>&1; then
        engine=docker
    elif command -v podman >/dev/null 2>&1; then
        engine=podman
    else
        printf 'smoke.sh: Docker or Podman is required\n' >&2
        exit 2
    fi
fi

# A tag of its own, so that a run on the server never changes the image that the
# next docker compose up there starts.
IMAGE=localhost/eoscloud-mcp-remote:smoke
PROJECT=eoscloud-mcp-remote-smoke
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
    "$engine" compose -p "$PROJECT" -f compose.yaml -f compose.local.yaml -f "$tmp/compose.smoke.yaml" "$@"
}

# Waits up to 90 seconds for GET /healthz to return 200. Leaves the last status
# in code and the seconds waited in i. The deadline is measured on the clock, so
# that slow answers count against it.
wait_for_healthz() {
    start=$(date +%s)
    code=
    while :; do
        code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/healthz" || true)
        i=$(($(date +%s) - start))
        [ "$code" = 200 ] && return 0
        [ "$i" -ge 90 ] && return 1
        sleep 1
    done
}

# Part 5 hands the files of its volume to uid 10001, which can be a user this
# script is not (Docker as root, rootless Podman's subordinate IDs). A container
# deletes them and opens the empty directory, so that this script can delete it.
empty_railway_data() {
    if [ -d "$tmp/railway-data" ]; then
        # shellcheck disable=SC2086
        "$engine" run --rm --user 0 --entrypoint find $RAILWAY_DATA "$IMAGE" /data -mindepth 1 -delete >/dev/null 2>&1 || true
        # shellcheck disable=SC2086
        "$engine" run --rm --user 0 --entrypoint chmod $RAILWAY_DATA "$IMAGE" 0777 /data >/dev/null 2>&1 || true
        rmdir "$tmp/railway-data" 2>/dev/null || true
    fi
}

cleanup() {
    if [ -n "$container" ]; then
        "$engine" rm -fv "$container" >/dev/null 2>&1 || true
    fi
    empty_railway_data
    if [ -n "$stack_up" ]; then
        "$engine" compose -p "$PROJECT" down >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp"
}

for tool in "$engine" curl jq; do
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

# podman-compose cannot run this script (it reads config --format json).
case "$("$engine" compose version 2>/dev/null || true)" in
    *"Docker Compose version"*) ;;
    *)
        printf 'smoke.sh: needs Docker Compose 2.24 or newer as "%s compose"; with Podman, see "With Podman" in README.md\n' "$engine" >&2
        exit 2
        ;;
esac
RAILWAY_DATA=

tmp=$(mktemp -d)
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# The containers' only settings: the endpoint's tool settings, and placeholders
# for the credentials, which the start-up checks require and no check here
# uses.
settings=.env
if [ ! -f "$settings" ]; then
    settings=.env.example
fi
{
    grep '^EOS_MCP_' "$settings" || true
    printf '%s\n' EOS_CLIENT_ID=smoke-placeholder EOS_CLIENT_SECRET=smoke-placeholder
} >"$tmp/smoke.env"
printf '%s\n' 'services:' '  mcp:' "    image: $IMAGE" '    env_file: !override' "      - $tmp/smoke.env" \
    >"$tmp/compose.smoke.yaml"
printf 'smoke.sh: tool settings from %s\n' "$settings"

section "Build"
compose build --quiet mcp
pass "built $IMAGE"

# --- Part 1: the tool list over stdio -----------------------------------------

# Sends initialize and tools/list to eoscloud-mcp in the image and prints the
# answer to tools/list. stdin stays open for a moment so that the answers
# arrive before the server exits. Arguments go to docker run.
tools_list() {
    { printf '%s\n' "$INITIALIZE" "$INITIALIZED" "$TOOLS_LIST"; sleep 3; } \
        | "$engine" run --rm -i --entrypoint eoscloud-mcp "$@" "$IMAGE" 2>>"$tmp/stdio.err" \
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

# The tool set of the optional write endpoint, as .env.write.example sets it:
# compute, buckets, eos_whoami and eos_search, without deleting, running
# commands, pushing files, restoring snapshots or cutting power.
write_enabled=$(sed -n 's/^EOS_MCP_ENABLED_TOOLS=//p' .env.write.example)
write_disabled=$(sed -n 's/^EOS_MCP_DISABLED_TOOLS=//p' .env.write.example)
write=$(tools_list -e EOS_MCP_ENABLED_TOOLS="$write_enabled" -e EOS_MCP_DISABLED_TOOLS="$write_disabled")
w=$(printf '%s' "$write" | jq '.result.tools | length' 2>/dev/null || true)
if [ -z "$w" ] || [ "$w" = null ] || [ "$w" -eq 0 ]; then
    fail "no tool list for the write endpoint's settings"
else
    outside=$(printf '%s' "$write" | jq -r '[.result.tools[].name | select(test("^(eos_compute_|eos_object_storage_bucket_|eos_whoami$|eos_search$)") | not)] | join(", ")')
    removed=$(printf '%s' "$write" | jq -r '[.result.tools[].name | select(test("_delete$|^eos_compute_vm_(exec|push|snapshot_restore|force_power_off)$|^eos_log(in_start|in_complete|out)$"))] | join(", ")')
    if [ -z "$outside" ] && [ -z "$removed" ] \
        && printf '%s' "$write" | jq -e '[.result.tools[].name] | index("eos_compute_vm_create")' >/dev/null; then
        pass "the write endpoint's tool set is compute and buckets, without the removed tools"
    else
        fail "the write endpoint's tool set is wrong; outside compute and buckets: ${outside:-none}; removed tools offered: ${removed:-none}"
    fi
fi
printf 'info  write endpoint offers %s tools (96 expected with eoscloud-mcp 0.21.1)\n' "${w:-no answer, so an unknown number of}"

unrestricted=$(tools_list)
all=$(printf '%s' "$unrestricted" | jq '.result.tools | length' 2>/dev/null || true)
printf 'info  unrestricted server offers %s tools (171 expected with eoscloud-mcp 0.21.1)\n' "${all:-no answer, so an unknown number of}"

# --- Part 2: the sign-in gate ---------------------------------------------------

section "Part 2: sign-in gate"

stack_up=1
if ! compose up --build --detach; then
    fail "compose up failed"
fi

if ! wait_for_healthz; then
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

    if sh scripts/check-endpoint.sh "$BASE_URL" >"$tmp/check-endpoint.out" 2>&1; then
        pass "scripts/check-endpoint.sh passes against the local stack"
    else
        fail "scripts/check-endpoint.sh failed against the local stack:"
        sed 's/^/      /' "$tmp/check-endpoint.out"
    fi

    compose logs --no-color mcp >"$tmp/stack.log" 2>&1 || true
    m=$(sed -n 's/.*tools removed by .*(\([0-9][0-9]*\) remaining)[[:space:]]*$/\1/p' "$tmp/stack.log" | tail -n 1)
    if [ -n "$m" ] && [ "$m" -ge 1 ] && [ "$m" -le "$n" ]; then
        pass "the log shows $m tools remaining, so the settings in $settings reached eoscloud-mcp"
    else
        fail "the log has no line ending in '(M remaining)' with M between 1 and $n"
    fi
fi

compose down >/dev/null 2>&1 || fail "compose down failed"
stack_up=

# --- Part 3: the start-up checks -----------------------------------------------

# Starts the image detached with the given run arguments, and lets uid 10001
# listen on port 80 as compose.yaml does. With "refuse", passes when the container exits within 20 seconds with the
# entrypoint's refusal, which has to contain expect_text when that is set; with
# "start", passes when it is still running after 10 seconds.
expect_text=
start_case() {
    expect=$1
    description=$2
    shift 2
    container=eoscloud-mcp-smoke-$$
    "$engine" rm -fv "$container" >/dev/null 2>&1 || true
    if ! "$engine" run -d --name "$container" --sysctl net.ipv4.ip_unprivileged_port_start=0 "$@" "$IMAGE" >/dev/null 2>"$tmp/run.err"; then
        fail "$description: $engine could not start the container: $(tail -n 1 "$tmp/run.err")"
        "$engine" rm -fv "$container" >/dev/null 2>&1 || true
        container=
        return 0
    fi

    limit=20
    [ "$expect" = start ] && limit=10
    i=0
    status=
    while [ "$i" -lt "$limit" ]; do
        status=$("$engine" inspect -f '{{.State.Status}}' "$container")
        # Podman says stopped until its clean-up after the exit has run.
        case "$status" in exited | dead | stopped) break ;; esac
        sleep 1
        i=$((i + 1))
    done
    status=$("$engine" inspect -f '{{.State.Status}}' "$container")
    exit_code=$("$engine" inspect -f '{{.State.ExitCode}}' "$container")
    "$engine" logs "$container" >"$tmp/case.log" 2>&1 || true
    refusal=$(grep -m 1 'docker-entrypoint: refusing to start' "$tmp/case.log" || true)
    "$engine" rm -fv "$container" >/dev/null 2>&1 || true
    container=

    case "$expect:$status" in
        refuse:exited | refuse:dead | refuse:stopped)
            if [ -n "$refusal" ] && [ "$exit_code" -ne 0 ] \
                && case "$refusal" in *"$expect_text"*) true ;; *) false ;; esac; then
                pass "$description: $refusal"
            else
                fail "$description: exited with status $exit_code, but not with the entrypoint's refusal: $(tail -n 1 "$tmp/case.log")"
            fi
            ;;
        refuse:*)
            fail "$description: still $status after $limit seconds"
            ;;
        start:running)
            pass "$description: still running after $limit seconds"
            ;;
        start:*)
            fail "$description: $status with status $exit_code; its log ends with: $(tail -n 1 "$tmp/case.log")"
            ;;
    esac
}

section "Part 3: start-up checks"

# GOOD is a complete configuration that starts. Each refusal case adds exactly
# one fault to it.
GOOD="-e EXTERNAL_URL=https://mcp.example.com -e NO_AUTO_TLS=true -e GITHUB_CLIENT_ID=x
 -e GITHUB_CLIENT_SECRET=y -e GITHUB_ALLOWED_USERS=someone -e EOS_CLIENT_ID=x -e EOS_CLIENT_SECRET=y
 -e EOS_MCP_READ_ONLY=1 -e EOS_MCP_DISABLED_TOOLS=$LOGIN_TOOLS"

# $GOOD is split into words on purpose.
# shellcheck disable=SC2086
{
    start_case start "complete configuration" $GOOD
    start_case refuse "no sign-in configured" $GOOD -e GITHUB_CLIENT_ID= -e GITHUB_CLIENT_SECRET=
    start_case refuse "GitHub client ID without its secret" $GOOD -e GITHUB_CLIENT_SECRET=
    start_case refuse "GitHub sign-in without an allow-list" $GOOD -e GITHUB_ALLOWED_USERS=
    start_case refuse "read-only mode missing" $GOOD -e EOS_MCP_READ_ONLY=
    start_case refuse "eos cloud credentials missing" $GOOD -e EOS_CLIENT_SECRET=
    start_case refuse "login tools offered" $GOOD -e EOS_MCP_DISABLED_TOOLS=
    start_case refuse "a tool pattern with [...]" $GOOD -e "EOS_MCP_DISABLED_TOOLS=eos_login_*,eos_log[!x]ut"
    start_case refuse "short password on a public address" \
        $GOOD -e GITHUB_CLIENT_ID= -e GITHUB_CLIENT_SECRET= -e PASSWORD=local-test
    start_case refuse "short password on an HTTPS:// address" \
        $GOOD -e EXTERNAL_URL=HTTPS://mcp.example.com -e GITHUB_CLIENT_ID= -e GITHUB_CLIENT_SECRET= -e PASSWORD=local-test
}

# --- Part 4: behind nginx -----------------------------------------------------

# compose.nginx.yaml with an https:// address and without TLS_ACCEPT_TOS: the
# proxy must order no certificate, serve plain HTTP on 127.0.0.1 only, and
# build its OAuth URLs from the https:// address that nginx serves. The address
# and a placeholder GitHub sign-in come from an env file, as on the server, so
# that a value set in compose.nginx.yaml would win over them and show up here.
# LOCAL_PORT in the environment wins over a LOCAL_PORT in .env.
section "Part 4: behind nginx"

PUBLIC_URL=https://mcp.example.com
{
    cat "$tmp/smoke.env"
    printf '%s\n' "EXTERNAL_URL=$PUBLIC_URL" GITHUB_CLIENT_ID=smoke-placeholder \
        GITHUB_CLIENT_SECRET=smoke-placeholder GITHUB_ALLOWED_USERS=smoke-placeholder
} >"$tmp/nginx.env"
printf '%s\n' 'services:' '  mcp:' "    image: $IMAGE" '    env_file: !override' "      - $tmp/nginx.env" \
    >"$tmp/compose.test.yaml"

compose_nginx() {
    LOCAL_PORT=8080 "$engine" compose -p "$PROJECT" -f compose.yaml -f compose.nginx.yaml -f "$tmp/compose.test.yaml" "$@"
}

if compose_nginx config --format json >"$tmp/nginx-config.json" 2>"$tmp/nginx-config.err" \
    && jq -e '[.services.mcp.ports[] | "\(.host_ip // ""):\(.published):\(.target)"] == ["127.0.0.1:8080:80"]' \
        "$tmp/nginx-config.json" >/dev/null; then
    pass "compose.nginx.yaml publishes one port, on 127.0.0.1 only"
else
    fail "compose.nginx.yaml does not publish exactly 127.0.0.1:8080:80: $(jq -c '[.services.mcp.ports[]? | {host_ip, published, target}]' "$tmp/nginx-config.json" 2>/dev/null || cat "$tmp/nginx-config.err")"
fi
# Docker lets uid 10001 listen on port 80 anyway, so only the configuration
# shows whether Podman would.
if jq -e '.services.mcp.sysctls["net.ipv4.ip_unprivileged_port_start"] == "0"' "$tmp/nginx-config.json" >/dev/null 2>&1; then
    pass "compose.yaml lets uid 10001 listen on ports 80 and 443 under Podman too"
else
    fail "compose.yaml does not set net.ipv4.ip_unprivileged_port_start=0, so the proxy cannot listen on port 80 under Podman"
fi

stack_up=1
if ! compose_nginx up --detach; then
    fail "compose up with compose.nginx.yaml failed"
fi

if ! wait_for_healthz; then
    fail "GET /healthz over plain HTTP did not return 200 within 90 seconds (last status: $code); container log:"
    compose_nginx logs --no-color --tail 20 mcp 2>&1 | sed 's/^/      /'
else
    pass "GET /healthz over plain HTTP returned 200 after about $i seconds"

    curl -s -o /dev/null -D "$tmp/nginx-mcp.headers" -X POST \
        -H 'Content-Type: application/json' -d "$INITIALIZE" "$BASE_URL/mcp" || true
    if grep -qi "^www-authenticate:.*resource_metadata=\"$PUBLIC_URL/" "$tmp/nginx-mcp.headers"; then
        pass "WWW-Authenticate points to $PUBLIC_URL"
    else
        fail "WWW-Authenticate does not point to $PUBLIC_URL"
    fi

    curl -s -o "$tmp/nginx-prm.json" "$BASE_URL/.well-known/oauth-protected-resource" || true
    curl -s -o "$tmp/nginx-as.json" "$BASE_URL/.well-known/oauth-authorization-server" || true
    if jq -e --arg u "$PUBLIC_URL/" '(.resource | startswith($u)) and (.authorization_servers | length > 0 and all(startswith($u)))' "$tmp/nginx-prm.json" >/dev/null 2>&1 \
        && jq -e --arg u "$PUBLIC_URL/" '[.issuer, .authorization_endpoint, .token_endpoint, .registration_endpoint] | all(type == "string" and startswith($u))' "$tmp/nginx-as.json" >/dev/null 2>&1; then
        pass "both /.well-known/ documents use $PUBLIC_URL"
    else
        fail "a /.well-known/ document has a URL that does not start with $PUBLIC_URL"
    fi
fi

compose_nginx down >/dev/null 2>&1 || fail "compose down failed"
stack_up=

# --- Part 5: as on Railway ----------------------------------------------------

# Railway starts the container as root when RAILWAY_RUN_UID=0, mounts its volume
# as root, health-checks PORT and sets RAILWAY_* variables (docs/railway.md).
# The start case mounts a directory that already holds files of another user
# and a link to a file outside, as after a restore (:Z relabels it for SELinux,
# where there is one); the refusal cases mount an empty tmpfs that belongs to
# root.
section "Part 5: as on Railway"

RAILWAY="-e RAILWAY_ENVIRONMENT_ID=smoke -e RAILWAY_VOLUME_MOUNT_PATH=/data -e PORT=8080"
ROOT_OWNED_DATA="--mount type=tmpfs,destination=/data,tmpfs-mode=0755"
mkdir -p "$tmp/railway-data/certs"
: >"$tmp/railway-data/db"
ln -s /etc/passwd "$tmp/railway-data/link"
chmod 0755 "$tmp/railway-data"
RAILWAY_DATA="-v $tmp/railway-data:/data:Z"

container=eoscloud-mcp-smoke-$$
"$engine" rm -fv "$container" >/dev/null 2>&1 || true
# shellcheck disable=SC2086
if ! "$engine" run -d --name "$container" --user 0 $RAILWAY_DATA -p 127.0.0.1:8080:8080 \
    $GOOD $RAILWAY "$IMAGE" >/dev/null 2>"$tmp/run.err"; then
    fail "started as root: $engine could not start the container: $(tail -n 1 "$tmp/run.err")"
elif ! wait_for_healthz; then
    fail "started as root, GET /healthz on PORT did not return 200 within 90 seconds (last status: $code); container log:"
    "$engine" logs --tail 20 "$container" 2>&1 | sed 's/^/      /'
else
    pass "started as root, GET /healthz on PORT returned 200 after about $i seconds"

    code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: healthcheck.railway.app' "$BASE_URL/healthz" || true)
    if [ "$code" = 200 ]; then
        pass "GET /healthz for the host healthcheck.railway.app returned 200"
    else
        fail "GET /healthz for the host healthcheck.railway.app returned $code; Railway's deploy health check would fail"
    fi

    # One line per running process of the two programs (zombies run nothing):
    # name, the four user IDs and the four group IDs (real, effective, saved,
    # file system), supplementary groups, no_new_privs, and whether its parent
    # is still the entrypoint, separated by |.
    # shellcheck disable=SC2016
    "$engine" exec --user 10001 "$container" sh -c '
        field() { sed -n "s/^$1:[[:space:]]*//p" "$status" | tr -s "[:space:]" " " | sed "s/ $//"; }
        for status in /proc/[0-9]*/status; do
            name=$(field Name 2>/dev/null) || continue
            case "$name" in mcp-auth-proxy | eoscloud-mcp) ;; *) continue ;; esac
            case "$(field State)" in Z*) continue ;; esac
            ppid=$(field PPid)
            parent=no
            if [ "$ppid" != 0 ] && tr "\0" " " <"/proc/$ppid/cmdline" 2>/dev/null | grep -q docker-entrypoint; then
                parent=yes
            fi
            printf "%s|%s|%s|%s|%s|%s\n" "$name" "$(field Uid)" "$(field Gid)" "$(field Groups)" "$(field NoNewPrivs)" "$parent"
        done' >"$tmp/railway.procs" 2>&1 || true
    ids='10001 10001 10001 10001'
    if grep -q '^mcp-auth-proxy|' "$tmp/railway.procs" && grep -q '^eoscloud-mcp|' "$tmp/railway.procs" \
        && ! grep -v "^[a-z-]*|$ids|$ids||1|no\$" "$tmp/railway.procs" >/dev/null; then
        pass "mcp-auth-proxy and eoscloud-mcp run as uid and gid 10001, without supplementary groups, with no_new_privs, and not under the entrypoint"
    else
        fail "the processes do not all run as uid and gid 10001 with no_new_privs: $(tr '\n' ';' <"$tmp/railway.procs")"
    fi

    # shellcheck disable=SC2016
    owners=$("$engine" exec "$container" sh -c 'stat -c "%u %a" "$DATA_PATH"; find "$DATA_PATH" ! -user 10001; stat -c "%u" /etc/passwd' 2>&1 || true)
    if [ "$owners" = "10001 700
0" ]; then
        pass "the volume and every file on it belong to uid 10001, and the file a link on it points to does not"
    else
        fail "after the start, owner and mode of the volume, the files on it not owned by uid 10001, and the owner of /etc/passwd are: $(printf '%s' "$owners" | tr '\n' ';')"
    fi
fi
"$engine" rm -fv "$container" >/dev/null 2>&1 || true
container=
empty_railway_data

# Each refusal case adds exactly one fault to the setup above.
# shellcheck disable=SC2086
{
    expect_text="RAILWAY_RUN_UID=0"
    start_case refuse "Railway volume without RAILWAY_RUN_UID=0" $ROOT_OWNED_DATA $GOOD $RAILWAY
    expect_text="NO_AUTO_TLS=true"
    start_case refuse "on Railway with automatic TLS" --user 0 $ROOT_OWNED_DATA $GOOD $RAILWAY -e NO_AUTO_TLS=
    expect_text="https://"
    start_case refuse "on Railway with an http:// address" \
        --user 0 $ROOT_OWNED_DATA $GOOD $RAILWAY -e EXTERNAL_URL=http://mcp.example.com
    expect_text="from 1 to 65535"
    start_case refuse "on Railway with PORT not a number" --user 0 $ROOT_OWNED_DATA $GOOD $RAILWAY -e PORT=web
    expect_text="must be :8080"
    start_case refuse "on Railway listening on another port" --user 0 $ROOT_OWNED_DATA $GOOD $RAILWAY -e LISTEN=:80
    expect_text="must be :8080"
    start_case refuse "on Railway listening on loopback only" \
        --user 0 $ROOT_OWNED_DATA $GOOD $RAILWAY -e LISTEN=127.0.0.1:8080
    expect_text="mount the volume at /data"
    start_case refuse "Railway volume mounted elsewhere" \
        --user 0 $ROOT_OWNED_DATA $GOOD $RAILWAY -e RAILWAY_VOLUME_MOUNT_PATH=/app/data
    expect_text=
}

# --- Result -------------------------------------------------------------------

printf '\n'
if [ "$failures" -eq 0 ]; then
    printf 'smoke.sh: all checks passed\n'
else
    printf 'smoke.sh: %s check(s) failed\n' "$failures"
    exit 1
fi
