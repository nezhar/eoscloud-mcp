#!/bin/sh
# Checks the server and .env before the first deploy, on the server, in the
# repository's directory:
#   sh scripts/preflight.sh
# It reads the configuration the way Docker Compose will (docker compose
# config), so COMPOSE_FILE and LOCAL_PORT in .env count. It prints no secret:
# for the keys and secrets it only says whether they are set. Run it as root
# to include the SSH and nginx checks. Exits 0 only when every check passes.
# With Podman instead of Docker it checks Podman (where Docker is not
# installed, or with CONTAINER_ENGINE=podman); run it as the user that runs
# the endpoint.
set -eu

cd "$(dirname "$0")/.."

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

section() {
    printf '\n== %s\n' "$*"
}

# True when a list has an entry, that is something besides commas and spaces.
has_entry() {
    [ -n "$(printf '%s' "$1" | tr -d ', \t\r\n')" ]
}

# True when version $1 (x.y.z, with an optional leading v) is at least $2.
version_at_least() {
    [ "$(printf '%s\n%s\n' "${1#v}" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)" = "$2" ]
}

# True when something on this machine listens on TCP port $1.
listening() {
    [ -n "$(ss -Hltn "( sport = :$1 )" 2>/dev/null)" ]
}

# The container engine: docker, or podman where docker is not installed.
engine=${CONTAINER_ENGINE:-}
if [ -z "$engine" ]; then
    if command -v docker >/dev/null 2>&1; then
        engine=docker
    elif command -v podman >/dev/null 2>&1; then
        engine=podman
    else
        printf 'preflight.sh: Docker or Podman is required\n' >&2
        exit 2
    fi
fi

for tool in "$engine" jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf 'preflight.sh: %s is required\n' "$tool" >&2
        exit 2
    fi
done
# Podman can stand behind a docker command (the podman-docker package).
kind=docker
case "$("$engine" --version 2>/dev/null || true)" in
    *[Pp]odman*) kind=podman ;;
esac

# True when catatonit is where Podman looks for it: init_path in
# containers.conf, its helper directories, or PATH.
catatonit_found() {
    for f in /usr/local/libexec/podman/catatonit /usr/local/lib/podman/catatonit \
        /usr/libexec/podman/catatonit /usr/lib/podman/catatonit; do
        [ -x "$f" ] && return 0
    done
    command -v catatonit >/dev/null 2>&1 && return 0
    for conf in /usr/share/containers/containers.conf /etc/containers/containers.conf \
        "${XDG_CONFIG_HOME:-$HOME/.config}/containers/containers.conf"; do
        p=$(sed -n 's/^[[:space:]]*init_path[[:space:]]*=[[:space:]]*"\(.*\)".*/\1/p' "$conf" 2>/dev/null | tail -n 1)
        [ -n "$p" ] && [ -x "$p" ] && return 0
    done
    return 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- Container engine ---------------------------------------------------------

if [ "$kind" = podman ] && [ "$engine" != podman ]; then
    section "Container engine ($engine, which runs Podman)"
else
    section "Container engine ($engine)"
fi

if "$engine" info >/dev/null 2>&1; then
    pass "$engine answers"
elif [ "$kind" = podman ]; then
    fail "podman info failed for this user"
else
    fail "the Docker engine does not answer to this user (is it running, and is the user in the docker group?)"
fi

# Docker Compose, also with Podman: podman compose runs it as its provider
# against Podman's API socket. podman-compose understands the Compose files
# from version 1.4 on (1.6 with compose.write.yaml), but not these scripts.
compose_version=
case "$("$engine" compose version 2>/dev/null || true)" in
    *"Docker Compose version"*) compose_version=$("$engine" compose version --short 2>/dev/null || true) ;;
esac
if [ -z "$compose_version" ]; then
    if [ "$kind" = podman ]; then
        fail "$engine compose does not run Docker Compose 2; install it (Ubuntu: docker-compose-v2; see \"With Podman\" in README.md), and remove an old docker-compose 1.x from PATH, which podman compose would run first"
    else
        fail "docker compose does not work; install Docker Engine with the Compose plugin"
    fi
elif version_at_least "$compose_version" 2.24.0; then
    pass "Docker Compose $compose_version (2.24 or newer)"
else
    fail "Docker Compose $compose_version is older than 2.24, which the Compose files need for !override"
fi

rootless=
if [ "$kind" = podman ]; then
    podman_version=$("$engine" version --format '{{.Client.Version}}' 2>/dev/null || true)
    if [ -z "$podman_version" ]; then
        fail "podman version does not answer"
    elif ! version_at_least "$podman_version" 4.9.0; then
        fail "Podman $podman_version is older than 4.9 (podman compose came with 4.7)"
    else
        pass "Podman $podman_version (4.9 or newer)"
    fi
    # Docker Compose 5.1.0, and only that release, refuses an API older than
    # 1.44, which Podman's compatible API reports from 5.8 on.
    if [ "$compose_version" = 5.1.0 ] && [ -n "$podman_version" ] && ! version_at_least "$podman_version" 5.8.0; then
        fail "Docker Compose 5.1.0 does not work with Podman $podman_version, whose API is older than 1.44; install another version of Docker Compose"
    elif [ -n "$compose_version" ] && ! "$engine" compose ls >/dev/null 2>&1; then
        fail "Docker Compose cannot reach Podman's API socket; systemctl --user enable --now podman.socket (as root: systemctl enable --now podman.socket)"
    fi
    if [ "$("$engine" info --format '{{.Host.Security.Rootless}}' 2>/dev/null || true)" = true ]; then
        rootless=1
        info "rootless Podman: without loginctl enable-linger $(id -un), this user's services (podman.socket, podman-restart.service) stop with the last session and do not start at boot"
    fi
    # compose.yaml has init: true, for which Podman runs catatonit.
    if catatonit_found; then
        pass "catatonit is installed (Compose's init: true needs it)"
    else
        fail "catatonit is missing; Podman cannot start the container with init: true without it (install the catatonit package)"
    fi
    info "after a reboot, Podman 5.8.2 or newer starts the endpoint again if podman-restart.service is enabled; older versions need $engine compose up -d"
fi

# --- .env ---------------------------------------------------------------------

section ".env"

if [ ! -f .env ]; then
    fail ".env is missing; cp .env.example .env && chmod 600 .env, then fill it in"
    printf '\npreflight.sh: stopped, because the remaining checks read .env\n'
    exit 1
fi

# Checks that a file with secrets is readable by its owner only and stays out
# of git.
check_secret_file() {
    mode=$(stat -c %a "$1" 2>/dev/null || true)
    if [ "$mode" = 600 ] || [ "$mode" = 400 ]; then
        pass "$1 has mode $mode"
    else
        fail "$1 has mode ${mode:-unknown}; chmod 600 $1"
    fi
    if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1; then
        if git ls-files --error-unmatch "$1" >/dev/null 2>&1; then
            fail "$1 is tracked by git; git rm --cached $1, and rotate every secret in it"
        elif git check-ignore -q "$1"; then
            pass "$1 is ignored by git"
        else
            fail "$1 is not ignored by git; .gitignore must list it"
        fi
    fi
}

check_secret_file .env

# Compose reads $NAME in an unquoted or double-quoted value as a variable and
# changes the value; $$ stands for one $. Only the keys are printed.
check_dollars() {
    dollar_keys=$(awk '
        /^[[:space:]]*#/ { next }
        match($0, /^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/) {
            key = substr($0, 1, RLENGTH - 1)
            sub(/^[[:space:]]*export[[:space:]]+/, "", key)
            gsub(/[[:space:]]/, "", key)
            value = substr($0, RLENGTH + 1)
            sub(/^[[:space:]]*/, "", value)
            gsub(/\$\$/, "", value)
            if (substr(value, 1, 1) != "\047" && index(value, "$") > 0) printf "%s ", key
        }' "$1")
    if [ -n "$dollar_keys" ]; then
        fail "a \$ outside single quotes in the value of: ${dollar_keys% }; write KEY='value' in $1"
    else
        pass "no value in $1 has a \$ outside single quotes"
    fi
}

check_dollars .env

if grep -q '^[[:space:]]*COMPOSE_FILE=.*compose\.write\.yaml' .env && [ ! -f .env.write ]; then
    fail ".env names compose.write.yaml, but .env.write is missing; cp .env.write.example .env.write && chmod 600 .env.write, then fill it in"
fi

# The merged configuration, as Compose will start it. It holds the secrets, so
# it stays in $tmp and only jq reads it.
if ! "$engine" compose config --format json >"$tmp/config.json" 2>/dev/null; then
    # Compose's message can quote a line of .env, so it is not shown here.
    fail "$engine compose config failed; run $engine compose config --quiet to see why"
    printf '\npreflight.sh: stopped, because the remaining checks need the configuration\n'
    exit 1
fi

# Prints the value of a variable in a service's environment; empty if unset.
env_value() {
    jq -r --arg s "$1" --arg k "$2" '.services[$s].environment[$k] // ""' "$tmp/config.json"
}

# Checks the public address, the sign-in and the eos cloud identity of a
# service. Leaves the host name of its EXTERNAL_URL in checked_host.
check_identity() {
    service=$1
    url=$(env_value "$service" EXTERNAL_URL)
    checked_host=$(printf '%s' "$url" | sed -n 's#^https://\([^/:]*\)/*$#\1#p')
    case "$checked_host" in
        '' | mcp.example.com | mcp-write.example.com)
            fail "$service: EXTERNAL_URL must be https://HOST with your host name, without a path or a port (it is '$url')"
            checked_host=
            ;;
        *) pass "$service: EXTERNAL_URL is $url" ;;
    esac

    for key in GITHUB_CLIENT_ID GITHUB_CLIENT_SECRET EOS_CLIENT_ID EOS_CLIENT_SECRET; do
        if [ -n "$(env_value "$service" "$key")" ]; then
            pass "$service: $key is set"
        else
            fail "$service: $key is empty"
        fi
    done

    # The entrypoint accepts either allow-list, as the proxy does.
    allowed=$(env_value "$service" GITHUB_ALLOWED_USERS)
    allowed_orgs=$(env_value "$service" GITHUB_ALLOWED_ORGS)
    if has_entry "$allowed"; then
        pass "$service: GITHUB_ALLOWED_USERS is $allowed"
    fi
    if has_entry "$allowed_orgs"; then
        pass "$service: GITHUB_ALLOWED_ORGS is $allowed_orgs"
    fi
    if ! has_entry "$allowed" && ! has_entry "$allowed_orgs"; then
        fail "$service: GITHUB_ALLOWED_USERS and GITHUB_ALLOWED_ORGS are both empty; the image refuses to start without one of them"
    fi

    if [ -n "$(env_value "$service" PASSWORD)" ] || [ -n "$(env_value "$service" PASSWORD_HASH)" ]; then
        fail "$service: PASSWORD or PASSWORD_HASH is set; on the server, sign-in goes through GitHub only"
    else
        pass "$service: no password sign-in"
    fi
}

check_identity mcp
host=$checked_host
external_url=$(env_value mcp EXTERNAL_URL)

case "$(env_value mcp EOS_MCP_READ_ONLY | tr '[:upper:]' '[:lower:]')" in
    1 | true | yes) pass "mcp: EOS_MCP_READ_ONLY is on" ;;
    *) fail "mcp: EOS_MCP_READ_ONLY is not 1; the endpoint would offer tools that change resources" ;;
esac

# --- Ports and TLS ------------------------------------------------------------

section "Ports and TLS"

if ! command -v ss >/dev/null 2>&1; then
    info "ss is missing, so the ports were not checked"
fi

# Reads nginx -T and prints "NAME TARGET" for each proxy_pass of each server
# block, once for every name in its server_name, or "NAME -" for a block
# without proxy_pass. Comments and quotes are dropped.
nginx_targets() {
    awk '
        function emit(  a, b, na, nb, x, y) {
            na = split(names, a, " ")
            nb = split(targets, b, " ")
            for (x = 1; x <= na; x++) {
                if (nb == 0) print a[x], "-"
                for (y = 1; y <= nb; y++) print a[x], b[y]
            }
        }
        {
            gsub(/"[^"]*#[^"]*"/, "x")
            gsub(/\047[^\047]*#[^\047]*\047/, "x")
            sub(/#.*/, "")
            gsub(/["\047]/, "")
            gsub(/[{};]/, " & ")
            n = split($0, t, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                w = t[i]
                if (w == "") continue
                if (w == "{") {
                    depth++
                    if (stmt[1] == "server" && ns == 1 && server == 0) { server = depth; names = ""; targets = "" }
                    ns = 0
                } else if (w == "}") {
                    if (depth == server) { emit(); server = 0 }
                    depth--
                    ns = 0
                } else if (w == ";") {
                    if (server && stmt[1] == "server_name") for (j = 2; j <= ns; j++) names = names " " stmt[j]
                    if (server && stmt[1] == "proxy_pass") targets = targets " " stmt[2]
                    ns = 0
                } else {
                    stmt[++ns] = w
                }
            }
        }'
}

# Checks a service that nginx forwards to: its port on 127.0.0.1 and, as root,
# nginx's server block for its host name. $2 is the host name, $3 the setting
# in .env that changes the port.
check_behind_nginx() {
    service=$1
    name=$2
    port_setting=$3
    local_port=$(jq -r --arg s "$service" '[.services[$s].ports[]? | select(.target == 80) | .published][0] // ""' "$tmp/config.json")
    bound=$(jq -r --arg s "$service" '[.services[$s].ports[]? | select(.target == 80) | .host_ip // ""][0] // ""' "$tmp/config.json")
    info "$service: behind nginx, listening on ${bound:-every address}:$local_port"
    if [ "$bound" != 127.0.0.1 ]; then
        fail "$service: its port is bound to '${bound:-every address}', not to 127.0.0.1"
    fi

    if [ -n "$("$engine" compose ps --quiet --status running "$service" 2>/dev/null || true)" ]; then
        info "$service is running already, so its port counts as taken by it"
    elif command -v ss >/dev/null 2>&1; then
        if listening "$local_port"; then
            fail "$service: port $local_port is taken; set $port_setting in .env to a free port, and use it in nginx's proxy_pass"
        else
            pass "$service: port $local_port is free"
        fi
    fi

    if [ "$(id -u)" = 0 ] && command -v nginx >/dev/null 2>&1 && [ -n "$name" ]; then
        if [ ! -f "$tmp/nginx.targets" ]; then
            nginx -T 2>/dev/null | nginx_targets >"$tmp/nginx.targets" || true
        fi
        if ! awk -v n="$name" '$1 == n { found = 1 } END { exit !found }' "$tmp/nginx.targets"; then
            info "$service: nginx has no server block for $name yet; nginx.conf.example has one"
            return 0
        fi
        pass "$service: nginx has a server block for $name"
        targets=$(awk -v n="$name" '$1 == n && $2 != "-" { print $2 }' "$tmp/nginx.targets" | sort -u)
        forwards=
        for target in $targets; do
            case "$target" in
                "http://127.0.0.1:$local_port" | "http://127.0.0.1:$local_port/"*) forwards=1 ;;
            esac
        done
        if [ -n "$forwards" ]; then
            pass "$service: nginx forwards $name to 127.0.0.1:$local_port"
        else
            fail "$service: nginx forwards $name to $(printf '%s' "${targets:-nothing}" | tr '\n' ' '), not to http://127.0.0.1:$local_port (a proxy_pass through an upstream block or in an included file has to be checked by hand)"
        fi
    fi
}

if [ "$(env_value mcp NO_AUTO_TLS)" = true ]; then
    if [ -n "$(env_value mcp TLS_ACCEPT_TOS)" ]; then
        info "TLS_ACCEPT_TOS is set but has no effect behind nginx"
    fi
    if command -v ss >/dev/null 2>&1; then
        for p in 80 443; do
            if listening "$p"; then
                pass "something listens on port $p (nginx, presumably)"
            else
                fail "nothing listens on port $p; behind nginx, nginx must serve 80 and 443"
            fi
        done
    fi
    check_behind_nginx mcp "$host" LOCAL_PORT
else
    case "$(env_value mcp TLS_ACCEPT_TOS | tr '[:upper:]' '[:lower:]')" in
        1 | true) pass "TLS_ACCEPT_TOS is set, so the proxy may order its certificate" ;;
        *) fail "TLS_ACCEPT_TOS is not set; the proxy does not start without it (or set COMPOSE_FILE for nginx)" ;;
    esac
    if [ -n "$rootless" ]; then
        start=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start 2>/dev/null || echo 1024)
        if [ "$start" -le 80 ]; then
            pass "rootless Podman may publish ports 80 and 443 (net.ipv4.ip_unprivileged_port_start is $start)"
        else
            fail "rootless Podman cannot publish ports 80 and 443 while net.ipv4.ip_unprivileged_port_start is $start; lower it to 80 (see \"With Podman\" in README.md), run Podman as root, or put nginx in front"
        fi
    fi
    if [ -n "$("$engine" compose ps --quiet --status running mcp 2>/dev/null || true)" ]; then
        info "the endpoint is running already, so ports 80 and 443 count as taken by it"
    elif command -v ss >/dev/null 2>&1; then
        for p in 80 443; do
            if listening "$p"; then
                fail "port $p is taken; if nginx serves it, use compose.nginx.yaml (see \"Behind nginx\" in README.md)"
            else
                pass "port $p is free"
            fi
        done
    fi
fi

# --- Write endpoint -----------------------------------------------------------

write_host=
# True when eoscloud-mcp would offer tool $1 with enabled list $2 and disabled
# list $3: no pattern in $3 matches it, and $2 is empty or a pattern in it
# matches. The entrypoint allows only names, * and ? in the lists, on which
# shell patterns and Go's path.Match agree.
tool_offered() {
    set -f
    old_ifs=$IFS
    IFS=,
    for pattern in $3; do
        pattern=$(printf '%s' "$pattern" | tr -d ' \t')
        # shellcheck disable=SC2254
        case "$1" in $pattern) IFS=$old_ifs; set +f; return 1 ;; esac
    done
    found=1
    if has_entry "$2"; then
        found=
        for pattern in $2; do
            pattern=$(printf '%s' "$pattern" | tr -d ' \t')
            # shellcheck disable=SC2254
            case "$1" in $pattern) found=1 ;; esac
        done
    fi
    IFS=$old_ifs
    set +f
    [ -n "$found" ]
}

if jq -e '.services["mcp-write"]' "$tmp/config.json" >/dev/null; then
    section "Write endpoint (compose.write.yaml)"

    check_secret_file .env.write
    check_dollars .env.write
    check_identity mcp-write
    write_host=$checked_host

    if [ "$(env_value mcp NO_AUTO_TLS)" != true ]; then
        fail "mcp-write: the write endpoint runs behind nginx only; COMPOSE_FILE must name compose.nginx.yaml as well"
    fi
    for key in EXTERNAL_URL GITHUB_CLIENT_ID EOS_CLIENT_ID; do
        value=$(env_value mcp-write "$key")
        if [ -n "$value" ] && [ "$value" = "$(env_value mcp "$key")" ]; then
            fail "mcp-write: $key is the same as the read-only endpoint's; the write endpoint needs its own"
        elif [ -n "$value" ]; then
            pass "mcp-write: $key is its own"
        fi
    done
    # The tools outside compute and buckets that change something, in
    # eoscloud-mcp 0.21.1 (the login tools are the entrypoint's check). None of
    # them may pass both lists, the way eoscloud-mcp applies them.
    enabled=$(env_value mcp-write EOS_MCP_ENABLED_TOOLS)
    disabled=$(env_value mcp-write EOS_MCP_DISABLED_TOOLS)
    let_through=
    for tool in eos_billing_account_create eos_billing_account_patch \
        eos_client_credential_create eos_client_credential_delete eos_client_credential_patch \
        eos_invitation_create eos_invitation_delete \
        eos_member_create eos_member_delete eos_member_patch \
        eos_object_storage_user_create eos_object_storage_user_delete \
        eos_object_storage_user_patch eos_object_storage_user_reset \
        eos_organization_create eos_organization_delete eos_organization_patch \
        eos_organization_restore eos_organization_undelete \
        eos_realm_cancel_restore eos_realm_create eos_realm_delete eos_realm_patch \
        eos_realm_restore eos_realm_suspend; do
        if tool_offered "$tool" "$enabled" "$disabled"; then
            let_through="$let_through $tool"
        fi
    done
    if ! has_entry "$enabled"; then
        fail "mcp-write: EOS_MCP_ENABLED_TOOLS is empty, so it would offer every tool that changes resources, members and Client Credentials included; keep the list from .env.write.example"
    elif [ -n "$let_through" ]; then
        fail "mcp-write: the tool lists let through$let_through; keep the lists from .env.write.example"
    else
        pass "mcp-write: the tool lists keep members, Client Credentials, billing, Realms, organizations and object storage users out"
    fi
    check_behind_nginx mcp-write "$write_host" WRITE_LOCAL_PORT
fi

# --- DNS ----------------------------------------------------------------------

section "DNS"

# Checks the A and AAAA records of a host name.
check_dns() {
    addresses=$(getent ahostsv4 "$1" 2>/dev/null | awk '{ print $1 }' | sort -u)
    if [ -z "$addresses" ]; then
        fail "$1 has no IPv4 address in DNS; add an A record for this server"
    else
        local_addresses=$(hostname -I 2>/dev/null || true)
        for a in $addresses; do
            case " $local_addresses " in
                *" $a "*) pass "$1 resolves to $a, an address of this server" ;;
                *) info "$1 resolves to $a, which is not an address of this server; fine if a public IP is forwarded here, otherwise fix the A record" ;;
            esac
        done
    fi
    if [ -n "$(getent ahostsv6 "$1" 2>/dev/null | awk '$1 !~ /^::ffff:/ { print $1 }')" ]; then
        info "$1 has an AAAA record; ports 80 and 443 must work over IPv6 too, or remove the record"
    fi
}

if [ -z "$host" ]; then
    info "skipped, because EXTERNAL_URL has no host name"
else
    check_dns "$host"
fi
if [ -n "$write_host" ]; then
    check_dns "$write_host"
fi

# --- SSH ----------------------------------------------------------------------

section "SSH"

if [ "$(id -u)" = 0 ] && command -v sshd >/dev/null 2>&1; then
    sshd -T >"$tmp/sshd.conf" 2>/dev/null || true
    if grep -qx 'passwordauthentication no' "$tmp/sshd.conf" \
        && grep -qx 'kbdinteractiveauthentication no' "$tmp/sshd.conf"; then
        pass "SSH accepts keys only"
    elif [ -s "$tmp/sshd.conf" ]; then
        fail "SSH accepts passwords; set PasswordAuthentication no and KbdInteractiveAuthentication no"
    else
        info "sshd -T printed nothing, so SSH was not checked"
    fi
elif [ "$(id -u)" = 0 ]; then
    info "sshd is not installed here, so SSH was not checked"
else
    info "run as root to check that SSH accepts keys only"
fi

# --- Result -------------------------------------------------------------------

printf '\n'
info "after $engine compose up, run sh scripts/check-endpoint.sh $external_url from another machine"
if [ "$failures" -eq 0 ]; then
    printf 'preflight.sh: all checks passed\n'
else
    printf 'preflight.sh: %s check(s) failed\n' "$failures"
    exit 1
fi
