# Notes for coding agents

This repository packages eos cloud's MCP server (`eoscloud-mcp`, stdio only) behind `mcp-auth-proxy`, which starts it as a child process and serves it at `https://HOST/mcp` behind an OAuth sign-in, with the full tool set: tools that create, change and delete resources included. Read [docs/design.md](docs/design.md) before changing anything; it says which facts were checked and which were not.

## Layout

| Path | Purpose |
| --- | --- |
| `docs/design.md` | The design |
| `docs/per-user-login.md` | Research and design for each person's own eos cloud login, not built |
| `README.md`, `AGENTS.md`, `.gitignore`, `.env.example` | The workflow from a first check to a deployed endpoint, rules, configuration template |
| `docs/reference.md`, `docs/podman.md` | The details behind the README (layout, configuration, versions, start-up checks, smoke test and CI), and what Podman needs |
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

## Rules

- Never commit secrets. Real values live only in `.env`, which is git-ignored, or in sealed Railway variables. `.env.example` holds keys and comments, never real values.
- Keep the word "volume" out of the `Dockerfile`, comments included: Railway refuses to build a Dockerfile with a `VOLUME` instruction, and CI checks for the word.
- Pin versions (image tags, package versions) and record them in `docs/reference.md`. The one exception is Debian: the base image `debian:trixie-slim` and the Debian packages installed from its archive (`ca-certificates`, and `curl` and `gpg` in the stage that fetches the apt key) stay unpinned, because Debian removes superseded package versions from its archive and a rebuild should pick up their security updates.
- Shell scripts are POSIX `sh`, start with `set -eu` and pass `shellcheck`.
- The Compose files are named `compose.yaml`, `compose.local.yaml`, `compose.vibepod.yaml` and `compose.nginx.yaml`.
- The endpoint is a full-featured MCP server: it offers every tool of `eoscloud-mcp`, those that create, change and delete resources included. Two groups stay off: the login tools (`eos_login_start`, `eos_login_complete`, `eos_logout`), which would let a signed-in person attach another eos cloud identity (the entrypoint refuses to start with them), and the object storage user tools (`eos_object_storage_user_*`), which can return S3 keys (`.env.example` turns them off, the entrypoint refuses to start with them, `scripts/preflight.sh` checks it before a deploy). What the tools can change is limited by the role of the Client Credentials.
- Write in English.

## Commands

```
docker build -t localhost/eoscloud-mcp-remote:local .
docker compose -f compose.yaml -f compose.local.yaml up --build -d
sh scripts/smoke.sh
shellcheck docker-entrypoint.sh scripts/*.sh
```

The local run needs `EOS_CLIENT_ID` and `EOS_CLIENT_SECRET` in `.env`, or the image refuses to start. Placeholders are enough for the sign-in checks; real calls need the Client Credentials.

CI (`.github/workflows/ci.yaml`) runs the last two on pushes to `main`, on pull requests and once a week. Keep the workflow's steps in line with these commands.
