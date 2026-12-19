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
| `Dockerfile`, `docker-entrypoint.sh` | One image with `mcp-auth-proxy` and `eoscloud-mcp`, and its start-up checks |
| `compose.yaml` | The setup on the server |
| `compose.local.yaml` | Override for a run on localhost without TLS |
| `scripts/smoke.sh` | Checks of the image and of the sign-in gate |
| `docs/operations.md` | Runbook |

## Configuration

Copy `.env.example` to `.env` and fill it in. `.env` is git-ignored and never committed. Both programs treat a key with an empty value as not set.

| Key | Purpose |
| --- | --- |
| `EXTERNAL_URL` | The public address and the base of every OAuth URL. With `https://` the proxy gets a Let's Encrypt certificate for that host; with `http://` it serves plain HTTP |
| `TLS_ACCEPT_TOS` | `1` accepts Let's Encrypt's terms. With an `https://` address the proxy does not start without it |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | The GitHub OAuth app that signs people in. Its callback URL is `<EXTERNAL_URL>/.auth/github/callback` |
| `GITHUB_ALLOWED_USERS` | Comma-separated GitHub usernames that may sign in, compared exactly. Never empty while GitHub sign-in is on: an empty list lets every GitHub account in |
| `PASSWORD` | Password login, for local runs only. Leave it unset on the server |
| `EOS_CLIENT_ID`, `EOS_CLIENT_SECRET` | Client Credentials of the dedicated, read-only service identity in eos cloud |
| `EOS_MCP_READ_ONLY` | `1` removes every tool that is not read-only |
| `EOS_MCP_DISABLED_TOOLS` | Removes the three login tools as well; they do nothing useful with Client Credentials |
| `EOS_MCP_MAX_RESPONSE_BYTES` | Caps a tool result at 120000 bytes, below the roughly 150,000 characters Claude's apps accept |

## Run it locally

Added by a later change.

## Deploy

Added by a later change.

## Status

Not deployed yet. Read-only by design.
