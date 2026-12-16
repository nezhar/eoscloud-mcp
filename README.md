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
| `docs/per-user-login.md` | Research and design for each person's own eos cloud login, not built |
| `README.md`, `AGENTS.md`, `.gitignore`, `.env.example` | Explanation, rules, configuration template |
| `Dockerfile`, `docker-entrypoint.sh`, `.dockerignore` | One image with `mcp-auth-proxy` and `eoscloud-mcp`, and its start-up checks |
| `compose.yaml` | The setup on the server |
| `compose.local.yaml` | Override for a run on localhost without TLS |
| `compose.nginx.yaml`, `nginx.conf.example` | Override and nginx server block for a server where nginx already serves ports 80 and 443 |
| `compose.write.yaml`, `.env.write.example`, `docs/write-endpoint.md` | Optional second endpoint with tools that change resources, off unless turned on |
| `docs/railway.md` | Guide for running the endpoint on Railway instead of a server |
| `scripts/smoke.sh` | Checks of the image and of the sign-in gate |
| `scripts/preflight.sh` | Checks of the server and of `.env` before a deploy, run on the server |
| `scripts/check-endpoint.sh` | Checks of a deployed endpoint from any machine, without signing in |
| `docs/operations.md` | Runbook |
| `.github/workflows/ci.yaml` | Builds the image and runs the smoke test and `shellcheck` on pushes to `main`, on pull requests and once a week |

## Configuration

Copy `.env.example` to `.env` and fill it in. `.env` is git-ignored and never committed. Both programs treat a key with an empty value as not set.

| Key | Purpose |
| --- | --- |
| `EXTERNAL_URL` | The public address and the base of every OAuth URL. With `https://` the proxy gets a Let's Encrypt certificate for that host, unless it runs behind nginx; with `http://` it serves plain HTTP |
| `TLS_ACCEPT_TOS` | `1` accepts Let's Encrypt's terms. With an `https://` address the proxy does not start without it, unless it runs behind nginx |
| `COMPOSE_FILE` | Only behind nginx: `compose.yaml:compose.nginx.yaml`, so that every `docker compose` command uses both files |
| `LOCAL_PORT` | Only behind nginx: the port on 127.0.0.1 that nginx forwards to; 8180 if unset |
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
| `mcp-auth-proxy` | 2.11.1 | `MCP_AUTH_PROXY_VERSION`, `MCP_AUTH_PROXY_DIGEST` | Binary copied from `ghcr.io/sigbit/mcp-auth-proxy:2.11.1`, pinned to the digest `sha256:2939ee28…` of its image index |
| `eoscloud-mcp` | 0.21.1 | `EOSCLOUD_MCP_VERSION` | Package `eoscloud-mcp=0.21.1` from `https://apt.eoscloud.io/eoscloud-mcp` (trixie) |

The build checks that eos cloud's apt key has the fingerprint in `EOSCLOUD_APT_KEY_FINGERPRINT` (`1D393D4408F6FFE5FDA9D7320FB2C77F8EE487A7`), because the key comes from the same host as the packages. The base image is `debian:trixie-slim`, which eos cloud's apt repository requires. It is not pinned to a digest on purpose: the monthly rebuild in the runbook pulls the newest one for Debian's security updates.

The CI workflow pins its one action, `actions/checkout`, to v7.0.1 by commit (`3d3c42e5aac5ba805825da76410c181273ba90b1`) in `.github/workflows/ci.yaml`.

## Image

`docker build -t eoscloud-mcp-remote:local .` builds the image. It runs as the user `mcp` (uid 10001) and keeps its state in `/data`, where Compose mounts a volume. Started as root, as on Railway, its entrypoint, `docker-entrypoint.sh`, first hands the files on a volume mounted at `/data` to uid 10001, and nothing else, then runs everything as that user, with `no_new_privs`. It refuses to start when:

- only one of `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET` is set, because the proxy turns GitHub sign-in on only with both;
- no sign-in is configured (`PASSWORD`, `PASSWORD_HASH` and `GITHUB_CLIENT_ID` are all empty or blank);
- `GITHUB_CLIENT_ID` is set while `GITHUB_ALLOWED_USERS` and `GITHUB_ALLOWED_ORGS` are empty, because the proxy would then let every GitHub account in;
- `GOOGLE_CLIENT_ID` or `OIDC_CLIENT_ID` is set, because their allow-lists have not been checked for this setup;
- `EOS_MCP_READ_ONLY` is not `1`, `true` or `yes`, unless `ALLOW_WRITE_TOOLS=1` is set as well;
- `EOS_CLIENT_ID` or `EOS_CLIENT_SECRET` is empty, because the endpoint signs in to eos cloud with Client Credentials;
- `EOS_MCP_ENABLED_TOOLS` or `EOS_MCP_DISABLED_TOOLS` holds anything besides tool names and the wildcards `*` and `?`, separated by commas, because the next check could not read other patterns the way `eoscloud-mcp` does;
- a login tool (`eos_login_start`, `eos_login_complete`, `eos_logout`) would be offered, because it would let anyone who signs in attach another eos cloud identity;
- `PASSWORD` is shorter than 20 characters and `EXTERNAL_URL` is anything but `http://localhost` or `http://127.0.0.1` (with any port, in any letter case);
- it cannot write to `/data`;
- it runs on Railway with a setting that does not work there (see [docs/railway.md](docs/railway.md));
- it is given arguments, which would bypass these checks.

A healthy start writes a line like `eoscloud-mcp: 99 tools removed by EOS_MCP_READ_ONLY/EOS_MCP_ENABLED_TOOLS/EOS_MCP_DISABLED_TOOLS (72 remaining)` to the container log. Then `GET /healthz` answers `200`, and `/mcp` answers `401` without a token.

## Run it locally

On your own machine, not on the server, where the first command would overwrite the server's `.env`. Needs a Docker engine with Compose 2.24 or newer.

```
cp .env.example .env
```

Put the Client ID and the secret of the eos cloud Client Credentials into `EOS_CLIENT_ID` and `EOS_CLIENT_SECRET` in `.env`; the image refuses to start without them. Then:

```
docker compose -f compose.yaml -f compose.local.yaml up --build -d
curl -s http://localhost:8080/healthz
```

The endpoint is then `http://localhost:8080/mcp`, and the sign-in password is `local-test`. `compose.local.yaml` publishes the port on 127.0.0.1 only, serves plain HTTP, turns on the password login, and runs as a Compose project of its own (`eoscloud-mcp-remote-local`) with a volume of its own. Stop it with:

```
docker compose -f compose.yaml -f compose.local.yaml down
```

`down` keeps the volume `eoscloud-mcp-remote-local_proxy-data`, so registered clients and their tokens survive a restart.

## Smoke test

```
sh scripts/smoke.sh
```

Needs a Docker engine with Compose 2.24 or newer, `curl`, `jq` and a free port 8080 on localhost. Run it on your own machine or in CI. It reads no secret: its containers get only the `EOS_MCP_*` lines of `.env` (or of `.env.example` if there is no `.env`) and placeholder credentials. They run in a Compose project of their own, `eoscloud-mcp-remote-smoke`, from an image tag of their own, `eoscloud-mcp-remote:smoke`, so a run never changes the image that the endpoint's next `docker compose up` starts. It checks everything that works without signing in:

1. Over stdio, `eoscloud-mcp` in the image offers only tools marked read-only, among them `eos_whoami` and `eos_compute_vm_list`, and no login tools. With the settings of `.env.write.example`, it offers only compute and bucket tools, `eos_whoami` and `eos_search`, and none of the tools the write endpoint removes. It prints the number of tools with the read-only settings, with the write endpoint's settings, and without restrictions (74, 96 and 171 with `eoscloud-mcp` 0.21.1).
2. The local stack answers `/healthz`, refuses `POST /mcp` without a token with `401` and a `WWW-Authenticate` header that points to the sign-in, serves both `/.well-known/` documents, passes `scripts/check-endpoint.sh`, and logs how many tools remain, which shows that the settings in `.env` reached `eoscloud-mcp`.
3. A complete configuration starts, and the container refuses to start, with the entrypoint's message, for each of the faults listed under "Image" that can be set from outside: no sign-in, a GitHub client ID without its secret, no allow-list, no read-only mode, no eos cloud credentials, login tools offered, a tool pattern with `[...]`, and a short password on a public address, also when it is spelled `HTTPS://`.
4. `compose.nginx.yaml` publishes one port, on 127.0.0.1 only. With it and an `https://` address, the endpoint serves plain HTTP without ordering a certificate, and its `WWW-Authenticate` header and both `/.well-known/` documents still use the `https://` address.
5. As on Railway: started as root with a volume that already holds files of another user and a link to a file outside it, the endpoint answers `/healthz` on `PORT`, also for Railway's health check host. `mcp-auth-proxy` and `eoscloud-mcp` run as uid and gid 10001, without supplementary groups, with `no_new_privs` and not under a root shell; every file on the volume belongs to uid 10001, and the file the link points to does not. Each Railway setting that would not work stops the start with the matching message: a volume without `RAILWAY_RUN_UID=0`, automatic TLS, an `http://` address, a `PORT` that is no port number, `LISTEN` on another port or on loopback only, and a volume mounted elsewhere.

It stops its stack again when it ends, also after a failed check or an interruption, and keeps its volume. Exit status 0 means every check passed.

GitHub Actions runs it too, with `shellcheck` and a check that the `Dockerfile` does not contain the word "volume", which Railway's build refuses, from `.github/workflows/ci.yaml`: on pushes to `main`, on pull requests, and every Monday. The weekly run builds without cache, so it notices when eos cloud's apt repository, the pinned `mcp-auth-proxy` image or the Debian base image stops working, even while nobody changes the repository. It needs no secrets.

## Deploy

### What you need first

- **A server:** a Linux VM with a public IPv4 address, Docker Engine with the Compose plugin, inbound TCP 80 and 443 open from anywhere, and SSH with keys only. One vCPU and 1 GB of memory should do, because the container only relays requests; this has not been measured yet.
- **A DNS record** for `HOST` that points to the server (an A record; an AAAA record only if the server serves 80 and 443 over IPv6 too).
- **Client Credentials in eos cloud:** in the settings of the Realm, team section, **Create credentials**, named `mcp-remote-readonly`, with an expiry date and no roles. Copy the Client ID and the secret into the password manager (the secret is shown once), and write the expiry date into "Expires on" in the runbook and into your calendar.
- **A GitHub OAuth app:** on GitHub, Settings, Developer settings, OAuth Apps, **New OAuth App**. Homepage URL `https://HOST`, callback URL `https://HOST/.auth/github/callback`. Then **Generate a new client secret**, and copy the Client ID and the secret into the password manager.

The secrets go into `.env` on the server and nowhere else. If a value contains `$`, put it in single quotes in `.env`, for example `EOS_CLIENT_SECRET='ab$cd'`; without them Compose reads `$cd` as a variable.

### Steps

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

### Acceptance

After the first deploy, and after every change to the sign-in:

1. In Claude, ask it to call `eos_whoami`, then to list the virtual machines. `eos_whoami` shows `"auth_flow": "client-credentials"` and the Client ID of `mcp-remote-readonly`; the list matches the console.
2. The connector's tool list has no tool that creates, deletes, updates, patches, runs commands, pushes files or logs in.
3. Sign in once with a GitHub account that is not in `GITHUB_ALLOWED_USERS`, or ask someone to. The proxy must refuse it.

Write the date and the result into "Checked and not yet checked" in `docs/design.md`.

### Behind nginx

On a server where nginx already serves ports 80 and 443, nginx holds the certificate and forwards `https://HOST` to the endpoint, which then serves plain HTTP on 127.0.0.1 only:

1. Get a certificate for `HOST` the way the server gets its other certificates, for example with `certbot certonly --nginx -d HOST`. The port-80 block in `nginx.conf.example` also lets certbot's webroot method through (`-w /var/www/letsencrypt`).
2. Fill `.env` as above, but leave `TLS_ACCEPT_TOS` unset and add:

   ```
   COMPOSE_FILE=compose.yaml:compose.nginx.yaml
   ```

   Every `docker compose` command, including those in the runbook, then uses `compose.nginx.yaml` as well. It publishes the endpoint on `127.0.0.1:8180` (`LOCAL_PORT` in `.env` changes the port) and sets `NO_AUTO_TLS=true`, so the proxy orders no certificate. `EXTERNAL_URL` stays `https://HOST`, because the proxy builds every OAuth URL from it.
3. `sh scripts/preflight.sh`, then `docker compose up --build -d`. On the server, `curl -s http://127.0.0.1:8180/healthz` prints `{"status":"ok"}`.
4. Copy `nginx.conf.example` to `/etc/nginx/conf.d/HOST.conf`, replace `HOST`, and run `nginx -t && systemctl reload nginx`. The server block turns off buffering and lets a stream stay quiet for up to an hour before nginx closes it, which MCP's event streams need.

Then `sh scripts/check-endpoint.sh https://HOST` passes from another machine, and clients connect as above. This assumes that nginx runs on the host itself. If nginx runs in a container, 127.0.0.1 is that container's own address, and the two containers need a common Docker network instead.

Updates, credential rotation, access changes, backups, logs and troubleshooting are in the runbook, [docs/operations.md](docs/operations.md).

### On Railway

Instead of a server, the endpoint can run as a Railway service, which serves HTTPS itself: no server, no DNS record for Let's Encrypt and no nginx, but less hardening, and Railway holds the secrets. [docs/railway.md](docs/railway.md) has the trade-offs, the variables and the steps.

## Write endpoint

The endpoint above is read-only. An optional second endpoint with tools that change resources, on its own hostname with its own sign-in and eos cloud identity, is described in [docs/write-endpoint.md](docs/write-endpoint.md). It is off unless `COMPOSE_FILE` names `compose.write.yaml`.

## Status

Not deployed yet. Read-only by design; the write endpoint is optional and off.
