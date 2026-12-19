# eoscloud-mcp-remote

eos cloud's MCP server, `eoscloud-mcp`, only speaks MCP over stdio, so it can only run as a subprocess of the client. This repository packages it behind `mcp-auth-proxy`, which starts it as a child process and serves it at `https://HOST/mcp` behind an OAuth sign-in. Claude on the web, desktop and mobile, Claude Code, and other MCP clients that connect to a URL can then use it. The background is in [docs/design.md](docs/design.md).

```
MCP client (Claude, Claude Code, ...)
      |  HTTPS on 443, OAuth 2.1 bearer token
      v
mcp-auth-proxy  ---- sign-in page: GitHub login, allow-list of usernames
      |  stdio (one child process in the same container)
      v
eoscloud-mcp    ---- read-only tool set
      |  HTTPS, OAuth2 client-credentials flow
      v
eos cloud API   ---- one Realm, credentials without roles
```

## Layout

| Path | Purpose |
| --- | --- |
| `docs/design.md` | The design |
| `README.md`, `AGENTS.md`, `.gitignore`, `.env.example` | Explanation, rules, configuration template |
| `Dockerfile`, `docker-entrypoint.sh`, `.dockerignore` | One image with `mcp-auth-proxy` and `eoscloud-mcp`, and its start-up checks |
| `compose.yaml` | The setup on the server |
| `compose.local.yaml` | Override for a run on localhost without TLS |
| `compose.nginx.yaml`, `nginx.conf.example` | Override and nginx server block for a server where nginx already serves ports 80 and 443 |
| `scripts/smoke.sh` | Checks of the image and of the sign-in gate |
| `scripts/preflight.sh` | Checks of the server and of `.env` before a deploy, run on the server |
| `scripts/check-endpoint.sh` | Checks of a deployed endpoint from any machine, without signing in |
| `docs/operations.md` | Runbook |
| `.github/workflows/ci.yaml` | Builds the image and runs the smoke test and `shellcheck` on every push, on pull requests and once a week |

## Configuration

Copy `.env.example` to `.env` and fill it in. `.env` is git-ignored and never committed. Both programs treat a key with an empty value as not set.

| Key | Purpose |
| --- | --- |
| `EXTERNAL_URL` | The public address and the base of every OAuth URL. With `https://` the proxy gets a Let's Encrypt certificate for that host, unless it runs behind nginx; with `http://` it serves plain HTTP |
| `TLS_ACCEPT_TOS` | `1` accepts Let's Encrypt's terms. With an `https://` address the proxy does not start without it, unless it runs behind nginx |
| `COMPOSE_FILE` | Only behind nginx: `compose.yaml:compose.nginx.yaml`, so that every `docker compose` command uses both files |
| `LOCAL_PORT` | Only behind nginx: the port on 127.0.0.1 that nginx forwards to; 8080 if unset |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | The GitHub OAuth app that signs people in. Its callback URL is `<EXTERNAL_URL>/.auth/github/callback` |
| `GITHUB_ALLOWED_USERS` | Comma-separated GitHub usernames that may sign in, compared exactly. Never empty while GitHub sign-in is on: an empty list lets every GitHub account in |
| `PASSWORD` | Password login, for local runs only. Leave it unset on the server |
| `EOS_CLIENT_ID`, `EOS_CLIENT_SECRET` | Client Credentials of the dedicated, read-only service identity in eos cloud |
| `EOS_MCP_READ_ONLY` | `1` removes every tool that is not read-only |
| `EOS_MCP_DISABLED_TOOLS` | Removes the three login tools as well; they do nothing useful with Client Credentials |
| `EOS_MCP_MAX_RESPONSE_BYTES` | Caps a tool result at 120000 bytes, below the roughly 150,000 characters Claude's apps accept |

## Versions

Pinned by build arguments in the `Dockerfile`, as of 12 December 2026:

| Program | Version | Build argument | Source |
| --- | --- | --- | --- |
| `mcp-auth-proxy` | 2.11.1 | `MCP_AUTH_PROXY_VERSION` | Binary copied from `ghcr.io/sigbit/mcp-auth-proxy:2.11.1` |
| `eoscloud-mcp` | 0.21.1 | `EOSCLOUD_MCP_VERSION` | Package `eoscloud-mcp=0.21.1` from `https://apt.eoscloud.io/eoscloud-mcp` (trixie) |

The base image is `debian:trixie-slim`, which eos cloud's apt repository requires.

The CI workflow pins its one action, `actions/checkout`, to v7.0.1 by commit (`3d3c42e5aac5ba805825da76410c181273ba90b1`) in `.github/workflows/ci.yaml`.

## Image

`docker build -t eoscloud-mcp-remote:local .` builds the image. It runs as the user `mcp` (uid 10001) and keeps its state in the volume `/data`. Its entrypoint, `docker-entrypoint.sh`, refuses to start when:

- no sign-in is configured (`PASSWORD`, `PASSWORD_HASH` and `GITHUB_CLIENT_ID` are all empty);
- `GITHUB_CLIENT_ID` is set while `GITHUB_ALLOWED_USERS` and `GITHUB_ALLOWED_ORGS` are empty, because the proxy would then let every GitHub account in;
- `GOOGLE_CLIENT_ID` or `OIDC_CLIENT_ID` is set, because their allow-lists have not been checked for this setup;
- `EOS_MCP_READ_ONLY` is not `1`, `true` or `yes`, unless `ALLOW_WRITE_TOOLS=1` is set as well;
- it is given arguments, which would bypass these checks.

A healthy start writes a line like `eoscloud-mcp: 97 tools removed by EOS_MCP_READ_ONLY/EOS_MCP_ENABLED_TOOLS/EOS_MCP_DISABLED_TOOLS (74 remaining)` to the container log. Then `GET /healthz` answers `200`, and `/mcp` answers `401` without a token.

## Run it locally

Needs a Docker engine with Compose 2.24 or newer.

```
cp .env.example .env
docker compose -f compose.yaml -f compose.local.yaml up --build -d
curl -s http://localhost:8080/healthz
```

The endpoint is then `http://localhost:8080/mcp`, and the sign-in password is `local-test`. `compose.local.yaml` publishes the port on 127.0.0.1 only, serves plain HTTP and turns on the password login. Stop it with:

```
docker compose -f compose.yaml -f compose.local.yaml down
```

`down` keeps the volume `eoscloud-mcp-remote_proxy-data`, so registered clients and their tokens survive a restart.

## Smoke test

```
sh scripts/smoke.sh
```

Needs a Docker engine with Compose 2.24 or newer, `curl`, `jq` and a free port 8080 on localhost; it copies `.env.example` to `.env` if there is no `.env`. It checks everything that works without signing in:

1. Over stdio, `eoscloud-mcp` in the image offers only tools marked read-only, among them `eos_whoami` and `eos_compute_vm_list`, and no login tools. It prints the number of tools with and without the restrictions (74 and 171 with `eoscloud-mcp` 0.21.1).
2. The local stack answers `/healthz`, refuses `POST /mcp` without a token with `401` and a `WWW-Authenticate` header that points to the sign-in, serves both `/.well-known/` documents, passes `scripts/check-endpoint.sh`, and logs how many tools remain, which shows that the settings in `.env` reached `eoscloud-mcp`.
3. The container refuses to start without a sign-in, with GitHub sign-in but no allow-list, and without read-only mode.
4. With `compose.nginx.yaml` and an `https://` address, the endpoint serves plain HTTP on localhost without ordering a certificate, and its `WWW-Authenticate` header and both `/.well-known/` documents still use the `https://` address.

It stops the stack again when it ends, also after a failed check, and keeps the volume. Exit status 0 means every check passed.

GitHub Actions runs it too, with `shellcheck`, from `.github/workflows/ci.yaml`: on every push, on pull requests, and every Monday. The weekly run builds without cache, so it notices when eos cloud's apt repository, the pinned `mcp-auth-proxy` image or the Debian base image stops working, even while nobody changes the repository. It needs no secrets.

## Deploy

On a Linux VM with a public IPv4 address, Docker Engine with the Compose plugin, inbound TCP 80 and 443 open from anywhere, and a DNS record for `HOST` that points to it:

```
git clone <this repository> && cd eoscloud-mcp-remote
cp .env.example .env && chmod 600 .env
# fill .env: EXTERNAL_URL=https://HOST, TLS_ACCEPT_TOS=1, the GitHub keys with
# GITHUB_ALLOWED_USERS, EOS_CLIENT_ID and EOS_CLIENT_SECRET; leave PASSWORD unset
sh scripts/preflight.sh
docker compose up --build -d
docker compose logs -f mcp
```

`scripts/preflight.sh` checks Docker, `.env`, the ports, the DNS record and, as root, SSH, and prints no secret. The proxy orders its certificate from Let's Encrypt on the first HTTPS request and keeps it in the volume. Then, from another machine, `sh scripts/check-endpoint.sh https://HOST` checks the certificate, the redirect from `http://`, the `401` without a token and the OAuth metadata, and the endpoint for clients is `https://HOST/mcp`:

- Claude: Customize > Connectors > Add custom connector, URL `https://HOST/mcp`, sign-in with OAuth, client registration automatic.
- Claude Code: `claude mcp add --transport http eoscloud https://HOST/mcp`, then `/mcp` to sign in.

### Behind nginx

On a server where nginx already serves ports 80 and 443, nginx holds the certificate and forwards `https://HOST` to the endpoint, which then serves plain HTTP on 127.0.0.1 only:

1. Get a certificate for `HOST` the way the server gets its other certificates, for example with certbot.
2. Fill `.env` as above, but leave `TLS_ACCEPT_TOS` unset and add:

   ```
   COMPOSE_FILE=compose.yaml:compose.nginx.yaml
   ```

   Every `docker compose` command, including those in the runbook, then uses `compose.nginx.yaml` as well. It publishes the endpoint on `127.0.0.1:8080` (`LOCAL_PORT` in `.env` changes the port) and sets `NO_AUTO_TLS=true`, so the proxy orders no certificate. `EXTERNAL_URL` stays `https://HOST`, because the proxy builds every OAuth URL from it.
3. `sh scripts/preflight.sh`, then `docker compose up --build -d`. On the server, `curl -s http://127.0.0.1:8080/healthz` prints `{"status":"ok"}`.
4. Copy `nginx.conf.example` to `/etc/nginx/conf.d/HOST.conf`, replace `HOST`, and run `nginx -t && systemctl reload nginx`. The server block turns off buffering and lets a stream stay quiet for up to an hour before nginx closes it, which MCP's event streams need.

Then `sh scripts/check-endpoint.sh https://HOST` passes from another machine, and clients connect as above. This assumes that nginx runs on the host itself. If nginx runs in a container, 127.0.0.1 is that container's own address, and the two containers need a common Docker network instead.

Updates, credential rotation, access changes, backups, logs and troubleshooting are in the runbook, [docs/operations.md](docs/operations.md).

## Status

Not deployed yet. Read-only by design.
