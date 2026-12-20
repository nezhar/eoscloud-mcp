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

## Layout

| Path | Purpose |
| --- | --- |
| `docs/design.md` | The design |
| `docs/per-user-login.md` | Research and design for each person's own eos cloud login, not built |
| `README.md`, `AGENTS.md`, `.gitignore`, `.env.example` | Explanation, rules, configuration template |
| `Dockerfile`, `docker-entrypoint.sh`, `.dockerignore` | One image with `mcp-auth-proxy` and `eoscloud-mcp`, and its start-up checks |
| `compose.yaml` | The setup on the server |
| `compose.local.yaml` | Override for a run on localhost without TLS |
| `compose.vibepod.yaml`, `docs/vibepod.md` | Override on top of `compose.local.yaml` that attaches the local endpoint to VibePod's network, and the guide for agents in VibePod containers |
| `compose.nginx.yaml`, `nginx.conf.example` | Override and nginx server block for a server where nginx already serves ports 80 and 443 |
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
| `EOS_CLIENT_ID`, `EOS_CLIENT_SECRET` | Client Credentials of the dedicated service identity in eos cloud; their role limits what the tools can change |
| `EOS_MCP_READ_ONLY` | `0` in `.env.example`: tools that create, change and delete resources are offered. `1` would remove every tool that is not read-only |
| `EOS_MCP_DISABLED_TOOLS` | Removes the three login tools, which do nothing useful with Client Credentials, and the object storage user tools, which can return S3 keys |
| `EOS_MCP_MAX_RESPONSE_BYTES` | Caps a tool result at 120000 bytes, below the roughly 150,000 characters Claude's apps accept |

## Versions

Pinned by build arguments in the `Dockerfile`, as of 12 December 2026:

| Program | Version | Build argument | Source |
| --- | --- | --- | --- |
| `mcp-auth-proxy` | 2.11.1 | `MCP_AUTH_PROXY_VERSION`, `MCP_AUTH_PROXY_DIGEST` | Binary copied from the image `ghcr.io/sigbit/mcp-auth-proxy:2.11.1`, pulled by the digest `sha256:2939ee28…` of its image index |
| `eoscloud-mcp` | 0.21.1 | `EOSCLOUD_MCP_VERSION` | Package `eoscloud-mcp=0.21.1` from `https://apt.eoscloud.io/eoscloud-mcp` (trixie) |

The build checks that eos cloud's apt key has the fingerprint in `EOSCLOUD_APT_KEY_FINGERPRINT` (`1D393D4408F6FFE5FDA9D7320FB2C77F8EE487A7`), because the key comes from the same host as the packages. The base image is `docker.io/library/debian:trixie-slim`, which eos cloud's apt repository requires. It is not pinned to a digest on purpose: the monthly rebuild in the runbook pulls the newest one for Debian's security updates.

The CI workflow pins its one action, `actions/checkout`, to v7.0.1 by commit (`3d3c42e5aac5ba805825da76410c181273ba90b1`) in `.github/workflows/ci.yaml`.

## Image

`docker build -t localhost/eoscloud-mcp-remote:local .` builds the image; `podman build` with the same arguments builds the same image. It runs as the user `mcp` (uid 10001) and keeps its state in `/data`, where Compose mounts a volume. Started as root, as on Railway, its entrypoint, `docker-entrypoint.sh`, first hands the files on a volume mounted at `/data` to uid 10001, and nothing else, then runs everything as that user, with `no_new_privs`. It refuses to start when:

- only one of `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET` is set, because the proxy turns GitHub sign-in on only with both;
- no sign-in is configured (`PASSWORD`, `PASSWORD_HASH` and `GITHUB_CLIENT_ID` are all empty or blank);
- `GITHUB_CLIENT_ID` is set while `GITHUB_ALLOWED_USERS` and `GITHUB_ALLOWED_ORGS` are empty, because the proxy would then let every GitHub account in;
- `GOOGLE_CLIENT_ID` or `OIDC_CLIENT_ID` is set, because their allow-lists have not been checked for this setup;
- `EOS_CLIENT_ID` or `EOS_CLIENT_SECRET` is empty, because the endpoint signs in to eos cloud with Client Credentials;
- `EOS_MCP_ENABLED_TOOLS` or `EOS_MCP_DISABLED_TOOLS` holds anything besides tool names and the wildcards `*` and `?`, separated by commas, because the next check could not read other patterns the way `eoscloud-mcp` does;
- a login tool (`eos_login_start`, `eos_login_complete`, `eos_logout`) would be offered, because it would let anyone who signs in attach another eos cloud identity;
- an object storage user tool (`eos_object_storage_user_*`) would be offered, because it could hand S3 keys that write to buckets to anyone who signs in;
- `PASSWORD` is shorter than 20 characters and `EXTERNAL_URL` is anything but `http://localhost` or `http://127.0.0.1` (with any port, in any letter case);
- it cannot write to `/data`;
- it runs on Railway with a setting that does not work there (see [docs/railway.md](docs/railway.md));
- it is given arguments, which would bypass these checks.

A healthy start writes a line like `eoscloud-mcp: 9 tools removed by EOS_MCP_READ_ONLY/EOS_MCP_ENABLED_TOOLS/EOS_MCP_DISABLED_TOOLS (162 remaining)` to the container log; with the settings of `.env.example` and `eoscloud-mcp` 0.21.1 it should end in `(162 remaining)`. The smoke test reads this line, and in CI it ends in `(162 remaining)`; a client signed in to the local endpoint listed the same 162 tools on 20 December 2026. Then `GET /healthz` answers `200`, and `/mcp` answers `401` without a token.

## Run it locally

On your own machine or a test host, not on the server, where the first command would overwrite the server's `.env`. Needs Docker with Compose 2.24 or newer, or Podman (see "With Podman", and write `podman` for `docker`).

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

To test it from an agent in a VibePod container, add `-f compose.vibepod.yaml`, which attaches the endpoint to `vibepod-network`; [docs/vibepod.md](docs/vibepod.md) has the port forwards and the sign-in.

### On a test host

A first run on another machine, before any server, needs only the eos cloud Client Credentials. Use a host on which nobody else has a shell: the password `local-test` lets anyone who can reach its port 8080 in. With Podman, set it up first as under "With Podman"; for this run it can be rootless.

Copy the repository without `.env`: `git clone https://github.com/nezhar/eoscloud-mcp.git && cd eoscloud-mcp`. Then, in that checkout:

1. `sh scripts/smoke.sh` builds the image and checks it without any secret. It must end with exit status 0.
2. `cp .env.example .env && chmod 600 .env`, then fill in `EOS_CLIENT_ID` and `EOS_CLIENT_SECRET`. Test credentials of their own (with the same role as the server's, expiring in a few days) keep the server's pair off the test host.
3. `docker compose -f compose.yaml -f compose.local.yaml up --build -d`. Once `docker compose -f compose.yaml -f compose.local.yaml logs mcp` shows a line ending in `(162 remaining)`, `sh scripts/check-endpoint.sh http://localhost:8080` must pass.
4. On your own machine, in a terminal of its own, forward the port, which the test host binds to 127.0.0.1 only: `ssh -N -o ExitOnForwardFailure=yes -L 8080:127.0.0.1:8080 TEST-HOST`. The local port has to be 8080 too, because every OAuth address is built from `http://localhost:8080`. Then, in the directory where you start Claude Code (the server is added for that directory only), `claude mcp add --transport http eoscloud-test http://localhost:8080/mcp`; `/mcp` in Claude Code signs in with the password `local-test`. Ask it to call `eos_whoami` and to list the virtual machines. Claude on the web cannot reach `localhost`; it needs the deployment under "Deploy".
5. Clean up: `docker compose -f compose.yaml -f compose.local.yaml down -v`, `rm .env`, `claude mcp remove eoscloud-test`, and delete the test credentials in eos cloud.

If a step fails, send the smoke test's output, `docker compose -f compose.yaml -f compose.local.yaml logs mcp`, the versions (`docker version` and `docker compose version`, or `podman version`, `podman compose version` and whether Podman runs rootless) and `/etc/os-release`. None of them holds a secret.

## Smoke test

```
sh scripts/smoke.sh
```

Needs Docker or Podman, Docker Compose 2.24 or newer (with Podman, see "With Podman"), `curl`, `jq` and a free port 8080 on localhost. It uses Docker where both engines are installed; `CONTAINER_ENGINE=podman sh scripts/smoke.sh` uses Podman. Run it on your own machine, on a test host or in CI. It reads no secret: its containers get only the `EOS_MCP_*` lines of `.env` (or of `.env.example` if there is no `.env`) and placeholder credentials. They run in a Compose project of their own, `eoscloud-mcp-remote-smoke`, from an image tag of their own, `localhost/eoscloud-mcp-remote:smoke`, so a run never changes the image that the endpoint's next `docker compose up` starts. It checks everything that works without signing in:

1. Over stdio, `eoscloud-mcp` in the image, with the tool settings of `.env.example`, offers `eos_whoami`, `eos_compute_vm_list` and `eos_compute_vm_create`, and neither login tools nor object storage user tools. It prints the number of tools with these settings and without restrictions (162 and 171 expected with `eoscloud-mcp` 0.21.1).
2. The local stack answers `/healthz`, refuses `POST /mcp` without a token with `401` and a `WWW-Authenticate` header that points to the sign-in, serves both `/.well-known/` documents, passes `scripts/check-endpoint.sh`, and logs how many tools remain, which shows that the settings in `.env` reached `eoscloud-mcp`.
3. A complete configuration starts, and the container refuses to start, with the entrypoint's message, for each of the faults listed under "Image" that can be set from outside: no sign-in, a GitHub client ID without its secret, no allow-list, no eos cloud credentials, login tools offered, object storage user tools offered, a tool pattern with `[...]`, and a short password on a public address, also when it is spelled `HTTPS://`.
4. `compose.nginx.yaml` publishes one port, on 127.0.0.1 only, and the configuration lets uid 10001 listen on ports 80 and 443 under Podman too. With it and an `https://` address, the endpoint serves plain HTTP without ordering a certificate, and its `WWW-Authenticate` header and both `/.well-known/` documents still use the `https://` address.
5. As on Railway: started as root with a volume that already holds files of another user and a link to a file outside it, the endpoint answers `/healthz` on `PORT`, also for Railway's health check host. `mcp-auth-proxy` and `eoscloud-mcp` run as uid and gid 10001, without supplementary groups, with `no_new_privs` and not under a root shell; every file on the volume belongs to uid 10001, and the file the link points to does not. Each Railway setting that would not work stops the start with the matching message: a volume without `RAILWAY_RUN_UID=0`, automatic TLS, an `http://` address, a `PORT` that is no port number, `LISTEN` on another port or on loopback only, and a volume mounted elsewhere.

It stops its stack again when it ends, also after a failed check or an interruption, and keeps its volume. Exit status 0 means every check passed.

GitHub Actions runs it too, with `shellcheck` and a check that the `Dockerfile` does not contain the word "volume", which Railway's build refuses, from `.github/workflows/ci.yaml`: on pushes to `main`, on pull requests, and every Monday. A second job builds the image with Podman, starts it rootless with `podman run` and the hardening options of `compose.yaml`, and runs the smoke test with Podman, through `podman compose`. The weekly run builds without cache, so it notices when eos cloud's apt repository, the pinned `mcp-auth-proxy` image or the Debian base image stops working, even while nobody changes the repository. It needs no secrets.

## With Podman

The image, the Compose files and the scripts work with Podman as well as with Docker: CI builds the image and runs the smoke test with both, Podman rootless (see "Checked and not yet checked" in [docs/design.md](docs/design.md) for what is still open). Write `podman` wherever this README and the runbook write `docker`, and `podman compose` for `docker compose`. It needs Podman 4.9 or newer (`podman version`; Debian 12 has 4.3, which has no `podman compose`) and:

- **Docker Compose**, which `podman compose` runs, in preference to podman-compose: the package `docker-compose` on Debian 13, `docker-compose-v2` on Ubuntu 24.04 (Ubuntu's `docker-compose` is the old 1.29), or the release file `docker-compose-linux-x86_64` from https://github.com/docker/compose/releases, checked against its `.sha256` file and installed as `/usr/local/bin/docker-compose` with mode 755. It must be 2.24 or newer, and not 5.1.0 with Podman before 5.8: that release refuses engines whose API is older than 1.44, and Podman reports 1.44 from 5.8 on. `podman compose version` must print `Docker Compose version` and such a version; an old `docker-compose` 1.x on the `PATH` comes first, so remove it, or set `PODMAN_COMPOSE_PROVIDER` to the full path of Docker Compose 2 (on Ubuntu `/usr/libexec/docker/cli-plugins/docker-compose`). podman-compose reads these Compose files from version 1.4 on, but cannot run `scripts/smoke.sh` and `scripts/preflight.sh`.
- **Podman's API socket**, which Docker Compose talks to: `systemctl --user enable --now podman.socket` as the user that runs the endpoint, in an SSH login as that user rather than after `su` or `sudo -u`; as root, `systemctl enable --now podman.socket`.
- **catatonit**, which Podman runs for Compose's `init: true` (package `catatonit`).

Choose first. As root, Podman behaves like Docker here and needs neither of the two settings below. Rootless, a container that breaks out is an ordinary user, not root, at the cost of these two settings; for a test host, rootless is enough. Rootless, as an ordinary user:

- It cannot publish ports 80 and 443 until the host lets ordinary users bind them. As root: `echo net.ipv4.ip_unprivileged_port_start=80 > /etc/sysctl.d/90-unprivileged-ports.conf && sysctl --system`. That lets every user on the host listen on 80 and above, so do it only on a host where nobody else logs in. Behind nginx, or for a local run, the endpoint needs no such port.
- `loginctl enable-linger USER` keeps the user's services, `podman.socket` among them, running without a session and starts them at boot.
- The files in the volume belong to a subordinate uid on the host (uid 10001 in the container). `podman unshare ls -ln ~/.local/share/containers/storage/volumes/eoscloud-mcp-remote_proxy-data/_data` shows them as the container does.

Inside the container, the proxy listens on 80 and 443 as uid 10001 without capabilities. Docker allows that; Podman only with the `sysctls` entry in `compose.yaml`, which therefore stays. After a reboot, Podman 5.8.2 or newer starts the endpoint again when `podman-restart.service` is enabled (as root: `systemctl enable podman-restart.service`; rootless: `systemctl --user enable podman-restart.service`). Older versions, among them Ubuntu 24.04's 4.9 and Debian 13's 5.4, start only containers with `restart: always` at boot, so there the endpoint stays down after a reboot until `podman compose up -d`. Podman keeps the container log in its own format and accepts `max-size`, but not `max-file`: at 10 MB it drops the older lines instead of keeping five files. `scripts/preflight.sh` checks the versions, the socket, catatonit and, rootless, the ports.

## Deploy

### What you need first

- **A server:** a Linux VM with a public IPv4 address, Docker Engine with the Compose plugin (or Podman, see "With Podman"), inbound TCP 80 and 443 open from anywhere, and SSH with keys only. One vCPU and 1 GB of memory should do, because the container only relays requests; this has not been measured yet.
- **A DNS record** for `HOST` that points to the server (an A record; an AAAA record only if the server serves 80 and 443 over IPv6 too).
- **Client Credentials in eos cloud:** in the settings of the Realm, team section, **Create credentials**, named `mcp-remote` and so assigned to the Realm, with an expiry date and the smallest role that does the job, for example Compute VM Manager to manage virtual machines; Realm Admin only if that is really intended. eos cloud's own limits apply on top: quotas per organization (networks, public IPs, vCPUs, storage, buckets) and, during the free Friends & Family phase, times when VMs or buckets cannot be created at all; see https://docs.eoscloud.io/insights/knownissues/. Credentials created for the organization instead give tokens without the Realm, and then every tool but `eos_whoami` fails with `JWT token missing eos.realm claim`. The role is the limit of what the tools can change: the tool list offers every tool that creates, changes or deletes. Copy the Client ID and the secret into the password manager (the secret is shown once), and write the expiry date into "Expires on" in the runbook and into your calendar.
- **A GitHub OAuth app:** on GitHub, Settings, Developer settings, OAuth Apps, **New OAuth App**. Homepage URL `https://HOST`, callback URL `https://HOST/.auth/github/callback`. Then **Generate a new client secret**, and copy the Client ID and the secret into the password manager.

The secrets go into `.env` on the server and nowhere else (for the first run on a test host, see "On a test host"). If a value contains `$`, put it in single quotes in `.env`, for example `EOS_CLIENT_SECRET='ab$cd'`; without them Compose reads `$cd` as a variable.

### Steps

```
git clone https://github.com/nezhar/eoscloud-mcp.git && cd eoscloud-mcp
cp .env.example .env && chmod 600 .env
# fill .env: EXTERNAL_URL=https://HOST, TLS_ACCEPT_TOS=1, the GitHub keys with
# GITHUB_ALLOWED_USERS, EOS_CLIENT_ID and EOS_CLIENT_SECRET; leave PASSWORD unset
sh scripts/preflight.sh
docker compose up --build -d
docker compose logs -f mcp
```

`scripts/preflight.sh` checks Docker (or Podman), `.env`, the ports, the DNS record and, as root, SSH, and prints no secret. The proxy orders its certificate from Let's Encrypt on the first HTTPS request and keeps it in the volume. Then, from another machine, `sh scripts/check-endpoint.sh https://HOST` checks the certificate, the redirect from `http://`, the `401` without a token and the OAuth metadata, and the endpoint for clients is `https://HOST/mcp`:

- Claude: Customize > Connectors > Add custom connector, URL `https://HOST/mcp`, sign-in with OAuth, client registration automatic.
- Claude Code: `claude mcp add --transport http eoscloud https://HOST/mcp`, then `/mcp` to sign in.

### Acceptance

After the first deploy, and after every change to the sign-in:

1. In Claude, ask it to call `eos_whoami`, then to list the virtual machines. `eos_whoami` shows `"auth_flow": "client-credentials"` and the Client ID of `mcp-remote`; the list matches the console.
2. The connector's tool list has no login tool (`eos_login_start`, `eos_login_complete`, `eos_logout`) and no object storage user tool (`eos_object_storage_user_*`). It does have tools that create, change and delete, such as `eos_compute_vm_create`; set the client to ask before each of them (see Security in `docs/design.md`).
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

## Status

Not deployed yet. Since 19 December 2026 the endpoint offers the full tool set, without login and object storage user tools; the earlier read-only endpoint and the optional write endpoint are gone.
