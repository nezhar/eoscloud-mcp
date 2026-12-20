# Reference

The README walks through the work in order; this page holds the details it links to.

## Layout

| Path | Purpose |
| --- | --- |
| `docs/design.md` | The design |
| `docs/reference.md` | The details behind the README: layout, configuration, versions, the image and its start-up checks, the smoke test and CI |
| `docs/podman.md` | What Podman needs, rootless or as root |
| `docs/per-user-login.md` | Research and design for each person's own eos cloud login, not built |
| `README.md`, `AGENTS.md`, `.gitignore`, `.env.example` | The workflow from a first check to a deployed endpoint, rules, configuration template |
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
- it runs on Railway with a setting that does not work there (see [railway.md](railway.md));
- it is given arguments, which would bypass these checks.

A healthy start writes a line like `eoscloud-mcp: 9 tools removed by EOS_MCP_READ_ONLY/EOS_MCP_ENABLED_TOOLS/EOS_MCP_DISABLED_TOOLS (162 remaining)` to the container log; with the settings of `.env.example` and `eoscloud-mcp` 0.21.1 it should end in `(162 remaining)`. The smoke test reads this line, and in CI it ends in `(162 remaining)`; a client signed in to the local endpoint listed the same 162 tools on 20 December 2026. Then `GET /healthz` answers `200`, and `/mcp` answers `401` without a token.

## Smoke test

```
sh scripts/smoke.sh
```

Needs Docker or Podman, Docker Compose 2.24 or newer (with Podman, see [podman.md](podman.md)), `curl`, `jq` and a free port 8080 on localhost. It uses Docker where both engines are installed; `CONTAINER_ENGINE=podman sh scripts/smoke.sh` uses Podman. Run it on your own machine, on a test host or in CI. It reads no secret: its containers get only the `EOS_MCP_*` lines of `.env` (or of `.env.example` if there is no `.env`) and placeholder credentials. They run in a Compose project of their own, `eoscloud-mcp-remote-smoke`, from an image tag of their own, `localhost/eoscloud-mcp-remote:smoke`, so a run never changes the image that the endpoint's next `docker compose up` starts. It checks everything that works without signing in:

1. Over stdio, `eoscloud-mcp` in the image, with the tool settings of `.env.example`, offers `eos_whoami`, `eos_compute_vm_list` and `eos_compute_vm_create`, and neither login tools nor object storage user tools. It prints the number of tools with these settings and without restrictions (162 and 171 expected with `eoscloud-mcp` 0.21.1).
2. The local stack answers `/healthz`, refuses `POST /mcp` without a token with `401` and a `WWW-Authenticate` header that points to the sign-in, serves both `/.well-known/` documents, passes `scripts/check-endpoint.sh`, and logs how many tools remain, which shows that the settings in `.env` reached `eoscloud-mcp`.
3. A complete configuration starts, and the container refuses to start, with the entrypoint's message, for each of the faults listed under "Image" that can be set from outside: no sign-in, a GitHub client ID without its secret, no allow-list, no eos cloud credentials, login tools offered, object storage user tools offered, a tool pattern with `[...]`, and a short password on a public address, also when it is spelled `HTTPS://`.
4. `compose.nginx.yaml` publishes one port, on 127.0.0.1 only, and the configuration lets uid 10001 listen on ports 80 and 443 under Podman too. With it and an `https://` address, the endpoint serves plain HTTP without ordering a certificate, and its `WWW-Authenticate` header and both `/.well-known/` documents still use the `https://` address.
5. As on Railway: started as root with a volume that already holds files of another user and a link to a file outside it, the endpoint answers `/healthz` on `PORT`, also for Railway's health check host. `mcp-auth-proxy` and `eoscloud-mcp` run as uid and gid 10001, without supplementary groups, with `no_new_privs` and not under a root shell; every file on the volume belongs to uid 10001, and the file the link points to does not. Each Railway setting that would not work stops the start with the matching message: a volume without `RAILWAY_RUN_UID=0`, automatic TLS, an `http://` address, a `PORT` that is no port number, `LISTEN` on another port or on loopback only, and a volume mounted elsewhere.

It stops its stack again when it ends, also after a failed check or an interruption, and keeps its volume. Exit status 0 means every check passed.

GitHub Actions runs it too, with `shellcheck` and a check that the `Dockerfile` does not contain the word "volume", which Railway's build refuses, from `.github/workflows/ci.yaml`: on pushes to `main`, on pull requests, and every Monday. A second job builds the image with Podman, starts it rootless with `podman run` and the hardening options of `compose.yaml`, and runs the smoke test with Podman, through `podman compose`. The weekly run builds without cache, so it notices when eos cloud's apt repository, the pinned `mcp-auth-proxy` image or the Debian base image stops working, even while nobody changes the repository. It needs no secrets.
