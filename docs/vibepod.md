# Testing the endpoint from a VibePod container

An agent in a VibePod container (Pi with `vp run pi`, Claude Code with `vp run claude`) can use the local endpoint of "Run it locally" in the README. `compose.vibepod.yaml` attaches the endpoint to VibePod's Docker network, `vibepod-network`, under the name `eoscloud-mcp`. The agent container forwards two ports, because of how OAuth works here:

- **The endpoint stays at `http://localhost:8080`.** The proxy builds every OAuth URL from `EXTERNAL_URL`. Pi (`Refusing to send OAuth credentials to non-HTTPS endpoint`) and the MCP SDK (`Issuer URL must be HTTPS`) accept plain HTTP only for `localhost` and `127.0.0.1`, so `http://eoscloud-mcp:8080` cannot sign in. Inside the agent container, `localhost:8080` is forwarded to `eoscloud-mcp:80`. Your browser on the host reaches the same address through the port that `compose.local.yaml` publishes, so the agent and the browser use one URL.
- **The OAuth callback comes back to the agent.** After sign-in, your browser on the host is sent to `http://localhost:8765/callback`. The agent listens on 8765 inside its container, on loopback only, so the container forwards 8766 to it, and `vp run` publishes it as `127.0.0.1:8765:8766`.

Tried on 19 and 20 December 2026 with Claude Code in a VibePod container, on `VIBEPOD_PORT=8090`: the endpoint answered on `vibepod-network` as `eoscloud-mcp`, Claude Code signed in through `/mcp` with the password `local-test`, and the tools worked. That container had no `socat`, so a small Python script did the forward to `eoscloud-mcp:80` instead; the `socat` lines below and Pi have not been tried against this endpoint. The same forwards work for vibepod-board's OAuth sign-in, with Pi 1.5.2.

## Start the endpoint

VibePod creates `vibepod-network` on its first `vp run`; Compose refuses to start until it exists (`docker network ls` shows it). If yours has another name, set `VIBEPOD_NETWORK`.

If port 8080 on the host is taken, for example by another local setup, pick another one with `VIBEPOD_PORT`, exported or in `.env`, for example `VIBEPOD_PORT=8090`. The endpoint then publishes that port on 127.0.0.1 and `EXTERNAL_URL` becomes `http://localhost:8090`; use that port everywhere below where 8080 appears, in the forward of the agent container too. The OAuth addresses only work when the agent and your browser use the same port.

`.env` is optional with this override. Either fill it in as under "Run it locally", or export the credentials in the shell that runs Compose (a leading space keeps the line out of the shell history where `HISTCONTROL` contains `ignorespace`):

```
 export EOS_CLIENT_ID=... EOS_CLIENT_SECRET=...
```

An exported value wins over `.env`. Without either, Compose stops with `export EOS_CLIENT_ID or set it in .env`. The tool settings (`EOS_MCP_READ_ONLY`, `EOS_MCP_DISABLED_TOOLS`, `EOS_MCP_MAX_RESPONSE_BYTES`) default to those of `.env.example`. Then:

```
docker compose -f compose.yaml -f compose.local.yaml -f compose.vibepod.yaml up --build -d
curl -s http://localhost:${VIBEPOD_PORT:-8080}/healthz
```

Stop it with the same three `-f` options and `down`, in a shell where the credentials are still exported (or `.env` exists), because Compose reads the files for `down` too. It is the same Compose project and volume as the plain local run (`eoscloud-mcp-remote-local`), so sign-ins carry over between the two.

Every container on `vibepod-network` can reach the endpoint, and the password `local-test` lets any of them sign in. Every one of them can then use the full tool set, tools that create, change and delete included, within the role of the credentials. Run it only on your own machine, with test credentials of their own that have the smallest role for the test and expire soon.

## Forward the ports in the agent container

The agent container needs `socat` and two forwards, started before the agent:

```
socat TCP-LISTEN:8080,bind=127.0.0.1,fork,reuseaddr TCP:eoscloud-mcp:80 &
socat TCP-LISTEN:8766,fork,reuseaddr TCP:127.0.0.1:8765 &
```

VibePod's overlay recipe "pi + vibepod-board (OAuth sign-in)" in `docs/overlays/recipes.md` of vibepod-cli builds such an overlay: it installs `socat` and wraps the image's entrypoint. Use it with `eoscloud-mcp:80` on local port 8080 instead of `vibepod-board:3000` on local port 3000.

The forward to `eoscloud-mcp` goes straight over `vibepod-network`, not through VibePod's proxy: `socat` ignores `HTTP_PROXY`, and the agent sends `localhost` past the proxy (`NO_PROXY`). With VibePod's strict network mode (vibepod-cli PR #255), agents sit on an internal network of their own, and this forward does not reach the endpoint; that case is not covered here.

## Sign in

Start the agent with the callback port published:

```
vp run pi -p 127.0.0.1:8765:8766
vp run claude -p 127.0.0.1:8765:8766
```

Only one of them can sign in at a time, because both use host port 8765.

**Pi**, in the container:

```
pi mcp add eoscloud --local --url http://localhost:8080/mcp --oauth-callback-port 8765
```

`--local` writes `.pi/mcp.json`, which Pi reads only once the project is trusted. Then `/mcp login eoscloud` in Pi opens the sign-in; open its URL in your browser on the host and enter `local-test`.

**Claude Code**, in `.mcp.json` in the project directory:

```json
{
  "mcpServers": {
    "eoscloud": {
      "type": "http",
      "url": "http://localhost:8080/mcp",
      "oauth": { "callbackPort": 8765 }
    }
  }
}
```

Then `/mcp` in Claude Code signs in, with `local-test` in your browser on the host.

Ask the agent to call `eos_whoami` and to list the virtual machines, as in the README's acceptance check.
