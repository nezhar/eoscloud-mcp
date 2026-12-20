# eoscloud-mcp-remote

eos cloud's MCP server, `eoscloud-mcp`, only speaks MCP over stdio, so it can only run as a subprocess of the client. This repository packages it behind `mcp-auth-proxy`, which starts it as a child process and serves it at `https://HOST/mcp` behind an OAuth sign-in. Claude on the web, desktop and mobile, Claude Code, and other MCP clients that connect to a URL can then use it. The background is in [docs/design.md](docs/design.md).

```
MCP client (Claude, Claude Code, ...)
      |  HTTPS on 443, OAuth 2.1 bearer token
      v
mcp-auth-proxy  ---- sign-in page: GitHub login, allow-list of usernames
      |  stdio (one child process in the same container)
      v
eoscloud-mcp    ---- full tool set, without login and object storage user tools
      |  HTTPS, OAuth2 client-credentials flow
      v
eos cloud API   ---- one Realm, credentials with the smallest role that does the job
```

The endpoint offers the full tool set of `eoscloud-mcp`, tools that create, change and delete resources included; only the login tools and the object storage user tools stay off. Everyone who signs in acts as the same eos cloud identity, so the role of its Client Credentials is the limit of what anyone can change, and clients should ask before every call that changes something. The layout, the configuration, the versions, the image's start-up checks and the smoke test in detail are in [docs/reference.md](docs/reference.md).

## Workflow

1. [Check the image](#check-the-image): build it and run the smoke test, without any secret.
2. [Run it locally](#run-it-locally): real eos cloud calls behind a password sign-in, on your own machine, on a test host or for an agent in a VibePod container.
3. [Get the accounts](#get-the-accounts): Client Credentials in eos cloud, a GitHub OAuth app, and a server with a DNS record, unless it runs on Railway.
4. [Deploy](#deploy): on the server, alone or behind nginx, or on Railway.
5. [Connect and accept](#connect-and-accept): add the endpoint in Claude and Claude Code, and run the acceptance checks.
6. [Operate](#operate): updates, credential rotation, access changes and incidents, from the runbook.

Every step works with Docker or with Podman. For Podman, set it up as in [docs/podman.md](docs/podman.md), then write `podman` for `docker` and `podman compose` for `docker compose`.

## Check the image

On your own machine, on a test host or in CI:

```
git clone https://github.com/nezhar/eoscloud-mcp.git && cd eoscloud-mcp
sh scripts/smoke.sh
```

It needs Docker or Podman, Docker Compose 2.24 or newer, `curl`, `jq` and a free port 8080 on localhost. It reads no secret and must end with exit status 0. It builds the image and checks, without signing in, the tool set, the sign-in gate, the entrypoint's refusals of unsafe settings, the setup behind nginx and a start as on Railway; [docs/reference.md](docs/reference.md#smoke-test) lists every check. CI runs it with Docker and with rootless Podman on pull requests, on pushes to `main` and every Monday.

## Run it locally

On your own machine or a test host, not on the server, where the first command would overwrite the server's `.env`. Use test Client Credentials of their own (see [Get the accounts](#get-the-accounts)), with the same role as the server's and expiring in a few days, so that the server's pair stays off the machine.

```
cp .env.example .env && chmod 600 .env
# fill in EOS_CLIENT_ID and EOS_CLIENT_SECRET; the image refuses to start without them
docker compose -f compose.yaml -f compose.local.yaml up --build -d
docker compose -f compose.yaml -f compose.local.yaml logs mcp
sh scripts/check-endpoint.sh http://localhost:8080
```

With `eoscloud-mcp` 0.21.1 the log shows a line ending in `(162 remaining)`. The endpoint is then `http://localhost:8080/mcp`, with the sign-in password `local-test`: `compose.local.yaml` publishes the port on 127.0.0.1 only, serves plain HTTP, turns on the password login, and runs as a Compose project of its own (`eoscloud-mcp-remote-local`) with a volume of its own. Add it to Claude Code in the directory where you start Claude Code (the server is added for that directory only), sign in with `/mcp` with that password, and ask it to call `eos_whoami` and to list the virtual machines:

```
claude mcp add --transport http eoscloud-local http://localhost:8080/mcp
```

Claude on the web cannot reach `localhost`; it needs a deployment.

- **On a test host,** use one on which nobody else has a shell: the password `local-test` lets anyone who can reach its port 8080 in. Forward the port from your own machine, in a terminal of its own: `ssh -N -o ExitOnForwardFailure=yes -L 8080:127.0.0.1:8080 TEST-HOST`. The local port has to be 8080 too, because every OAuth address is built from `http://localhost:8080`. With Podman, rootless is enough for this run.
- **For an agent in a VibePod container,** add `-f compose.vibepod.yaml` to the Compose commands, which attaches the endpoint to `vibepod-network`; [docs/vibepod.md](docs/vibepod.md) has the port forwards and the sign-in for Pi and Claude Code.

`docker compose -f compose.yaml -f compose.local.yaml down` stops it and keeps the volume `eoscloud-mcp-remote-local_proxy-data`, so registered clients and their tokens survive a restart; `down -v` removes the volume too. When you are done: `down -v`, `rm .env`, `claude mcp remove eoscloud-local`, and delete the test credentials in eos cloud.

If a step fails, send the smoke test's output, `docker compose -f compose.yaml -f compose.local.yaml logs mcp`, the versions (`docker version` and `docker compose version`, or `podman version`, `podman compose version` and whether Podman runs rootless) and `/etc/os-release`. None of them holds a secret.

## Get the accounts

- **Client Credentials in eos cloud:** in the settings of the Realm, team section, **Create credentials**, named `mcp-remote` and so assigned to the Realm, with an expiry date and the smallest role that does the job, for example Compute VM Manager to manage virtual machines; Realm Admin only if that is really intended. eos cloud's own limits apply on top: quotas per organization (networks, public IPs, vCPUs, storage, buckets) and, during the free Friends & Family phase, times when VMs or buckets cannot be created at all; see https://docs.eoscloud.io/insights/knownissues/. Credentials created for the organization instead give tokens without the Realm, and then every tool but `eos_whoami` fails with `JWT token missing eos.realm claim`. The role is the limit of what the tools can change: the tool list offers every tool that creates, changes or deletes. Copy the Client ID and the secret into the password manager (the secret is shown once), and write the expiry date into "Expires on" in the runbook and into your calendar.
- **A GitHub OAuth app:** on GitHub, Settings, Developer settings, OAuth Apps, **New OAuth App**. Homepage URL `https://HOST`, callback URL `https://HOST/.auth/github/callback`. Then **Generate a new client secret**, and copy the Client ID and the secret into the password manager.
- **A server:** a Linux VM with a public IPv4 address, Docker Engine with the Compose plugin (or Podman, see [docs/podman.md](docs/podman.md)), inbound TCP 80 and 443 open from anywhere, and SSH with keys only. One vCPU and 1 GB of memory should do, because the container only relays requests; this has not been measured yet.
- **A DNS record** for `HOST` that points to the server (an A record; an AAAA record only if the server serves 80 and 443 over IPv6 too).

On Railway there is no server and no DNS record to set up; see [docs/railway.md](docs/railway.md).

The secrets go into `.env` on the server and nowhere else (for a local run, see "Run it locally"). If a value contains `$`, put it in single quotes in `.env`, for example `EOS_CLIENT_SECRET='ab$cd'`; without them Compose reads `$cd` as a variable.

## Deploy

### On a server

```
git clone https://github.com/nezhar/eoscloud-mcp.git && cd eoscloud-mcp
cp .env.example .env && chmod 600 .env
# fill .env: EXTERNAL_URL=https://HOST, TLS_ACCEPT_TOS=1, the GitHub keys with
# GITHUB_ALLOWED_USERS, EOS_CLIENT_ID and EOS_CLIENT_SECRET; leave PASSWORD unset
sh scripts/preflight.sh
docker compose up --build -d
docker compose logs -f mcp
```

`scripts/preflight.sh` checks Docker (or Podman), `.env`, the ports, the DNS record and, as root, SSH, and prints no secret. The proxy orders its certificate from Let's Encrypt on the first HTTPS request and keeps it in the volume. Then, from another machine, `sh scripts/check-endpoint.sh https://HOST` checks the certificate, the redirect from `http://`, the `401` without a token and the OAuth metadata.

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

Then `sh scripts/check-endpoint.sh https://HOST` passes from another machine, and clients connect as under "Connect and accept". This assumes that nginx runs on the host itself. If nginx runs in a container, 127.0.0.1 is that container's own address, and the two containers need a common Docker network instead.

### On Railway

Instead of a server, the endpoint can run as a Railway service, which serves HTTPS itself: no server, no DNS record for Let's Encrypt and no nginx, but less hardening, and Railway holds the secrets. [docs/railway.md](docs/railway.md) has the trade-offs, the variables and the steps.

## Connect and accept

The endpoint for clients is `https://HOST/mcp`:

- Claude: Customize > Connectors > Add custom connector, URL `https://HOST/mcp`, sign-in with OAuth, client registration automatic.
- Claude Code: `claude mcp add --transport http eoscloud https://HOST/mcp`, then `/mcp` to sign in.

Set every tool that creates, changes or deletes to ask before it runs: in Claude, in the connector's per-tool permissions; in Claude Code, by leaving these tools out of the allowed tools.

After the first deploy, and after every change to the sign-in:

1. In Claude, ask it to call `eos_whoami`, then to list the virtual machines. `eos_whoami` shows `"auth_flow": "client-credentials"` and the Client ID of `mcp-remote`; the list matches the console.
2. The connector's tool list has no login tool (`eos_login_start`, `eos_login_complete`, `eos_logout`) and no object storage user tool (`eos_object_storage_user_*`). It does have tools that create, change and delete, such as `eos_compute_vm_create`; each of them asks before it runs, as set above (see Security in `docs/design.md`).
3. Sign in once with a GitHub account that is not in `GITHUB_ALLOWED_USERS`, or ask someone to. The proxy must refuse it.

Write the date and the result into "Checked and not yet checked" in `docs/design.md`.

## Operate

[docs/operations.md](docs/operations.md) is the runbook: updates and the monthly rebuild, rotating the Client Credentials before they expire, adding and removing a person, backups, logs, what to do when someone unexpected signed in or a secret leaked, when Claude cannot connect, certificates, and rotating the GitHub client secret.

## Status

Not deployed yet. Since 19 December 2026 the endpoint offers the full tool set, without login and object storage user tools; the earlier read-only endpoint and the optional write endpoint are gone.
