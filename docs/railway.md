# Run it on Railway

[Railway](https://railway.com) can run the read-only endpoint instead of a server of your own. It builds the repository's `Dockerfile`, runs the same image as one service, and serves HTTPS on a `*.up.railway.app` domain or on a domain of your own. There is no server to keep up to date and no nginx. What that costs in control is under "What is weaker than on a server of your own"; read it before you decide.

This page covers the read-only endpoint only. The write endpoint ([write-endpoint.md](write-endpoint.md)) would be a second Railway service with its own volume and variables, and has not been worked out for Railway.

Written on 16 December 2026 from Railway's documentation of that day. Tried without Railway, with the real binaries and a stand-in for Docker (see "Checked and not yet checked" in [design.md](design.md)); not deployed on Railway yet.

## How it differs from the Compose setup

| | Server with Compose | Railway |
| --- | --- | --- |
| HTTPS | The proxy gets a Let's Encrypt certificate, or nginx holds one | Railway's edge serves HTTPS and redirects plain `http://` GET requests; the proxy serves plain HTTP on port 8080 (`NO_AUTO_TLS=true`) |
| State | The named volume `eoscloud-mcp-remote_proxy-data` at `/data` | A Railway volume at `/data` |
| User | The container runs as uid 10001 | Railway mounts volumes as root, so the container starts as root (`RAILWAY_RUN_UID=0`). The entrypoint then only hands the volume to uid 10001 and runs everything else as that user, with no supplementary groups and with `no_new_privs` |
| Secrets | `.env` on the server, mode 600 | Railway variables; the two secrets sealed |
| Health check and restarts | Compose's restart policy `unless-stopped` | The service's settings: health check `/healthz`, restart policy **Always** |
| Logs | `docker compose logs`, rotated at 5 × 10 MB (with Podman, 10 MB) | `railway logs`, kept as long as your Railway plan keeps them. Railway marks every line of the proxy as an error, because the proxy logs to stderr |

The entrypoint knows it runs on Railway from `RAILWAY_ENVIRONMENT_ID`, which Railway sets. On top of the checks in the README it then refuses to start when `NO_AUTO_TLS` is not `true`, when `TLS_CERT_FILE` or `TLS_KEY_FILE` is set, when `EXTERNAL_URL` is not an `https://` address, when `PORT` is not a port number, when `LISTEN` is set to anything but `:PORT` on every address, and when the volume is mounted elsewhere than `/data`. Without a volume it starts, with a warning. Anywhere, it refuses to start when it cannot write to `/data`, which on Railway means that `RAILWAY_RUN_UID=0` is missing.

Railway refuses to build a `Dockerfile` that declares a volume, so the image declares none, and CI keeps the word out of the `Dockerfile` ([design.md](design.md), "On Railway").

## What is weaker than on a server of your own

- **Hardening.** Compose runs the container with a read-only root file system, without any Linux capability and with `no-new-privileges`. Railway's documentation offers none of these. Here the image's own user and the entrypoint's drop to uid 10001 with `no_new_privs` are what is left. The part that runs as root only gives the files on the volume at `/data` to uid 10001, staying on the volume's file system, and starts the entrypoint again as uid 10001.
- **Secrets.** The eos cloud Client Secret and the GitHub client secret are kept by Railway. Sealed variables are not shown in the dashboard and not handed out by the API or by `railway variable list`, but Railway gives them to every build and deployment of the service. The `Dockerfile` declares no build argument with their names, so no build step can read them. In the running container they are in the process environment, and `railway ssh` opens a shell there, where they and the signing keys in `/data` can be read.
- **Who can change it.** Members of the Railway workspace with more than the Deployer role can change variables, the allow-list included, and anyone who can deploy can run other code in the service. Keep the project in a workspace with only the people who would also have SSH access to the server.
- **Downtime on each deploy.** A service with a volume is stopped before its new deployment starts, so every deploy and every change to a variable interrupts the endpoint briefly. Railway also redeploys services on its own, for example when it moves them to another host.
- **One instance.** A service with a volume has no replicas.
- **Stopping.** Railway stops a deployment with SIGTERM and, unless `RAILWAY_DEPLOYMENT_DRAINING_SECONDS` is set, kills it at once. `mcp-auth-proxy` shuts down cleanly on SIGINT only, so it exits at once on SIGTERM either way, and requests in flight are cut off. Its token store (bbolt) writes every change to disk before it answers, so a sign-in that succeeded is not lost.
- **Long streams.** Railway closes a request after 5 minutes without data and after 15 minutes in any case. Clients open their event stream (`GET /mcp`) again; Claude gives up on a tool call after 240 seconds anyway.
- **Addresses in the log.** The proxy does not trust forwarded headers (`TRUSTED_PROXIES` is unset), so its log shows Railway's edge instead of the person's address. Railway's HTTP log has the person's address in its JSON form (`railway logs --http --json`, field `srcIp`).
- **Region.** The service and its volume run in the region chosen for the service: Railway offers California, Virginia, Amsterdam and Singapore. Choose it before the volume is added; moving a volume to another region later means downtime.

## What you need first

- A Railway account on a paid plan (Hobby or Pro). On the Free plan and in the trial the restart policy **Always** is not available, and **On Failure** stops after 10 restarts: after the tenth time `eoscloud-mcp` fails, the endpoint stays down.
- The Railway CLI on your own machine, signed in with `railway login`.
- **Client Credentials in eos cloud**, as described in the README under "What you need first".
- A checkout of this repository on your machine. The CLI uploads it (`railway up`), so the repository does not have to be on GitHub. Files in `.gitignore`, such as `.env` and the CLI's link directory `.railway/`, are not uploaded.

The GitHub OAuth app is created in step 4, once the address is known.

## Steps

1. In the checkout, create a project and an empty service. `railway add` links the checkout to the new service:

   ```
   railway init --name eoscloud-mcp-remote
   railway add --service mcp
   ```

2. In the dashboard, open the service, **Settings**:
   - **Region**: Amsterdam (EU West) if your team works from Europe.
   - **Healthcheck Path**: `/healthz`. Railway then switches traffic to a new deployment only once the proxy answers there, on `PORT`.
   - **Restart Policy**: **Always**.

   The dashboard stages these changes until they are applied: click **Deploy** in the banner on the canvas, holding Alt to apply them without a deployment.

3. Add the volume and a domain on port 8080:

   ```
   railway volume add --mount-path /data
   railway domain --port 8080
   ```

   The second command prints the service's address, `https://<name>.up.railway.app`; below it is called `https://DOMAIN`, and `railway domain list` shows it again. Then, in the dashboard, the service's **Backups** tab: turn on the daily and the weekly schedule (kept 6 and 27 days).

   For a domain of your own instead, `railway domain mcp.example.com --port 8080` prints a CNAME and a TXT record to add at your DNS provider. Railway answers `404` on that domain until it has seen the TXT record, and issuing its certificate can take up to an hour. Use that domain as `DOMAIN` everywhere below.

4. Create the GitHub OAuth app as in the README, with the homepage URL `https://DOMAIN` and the callback URL `https://DOMAIN/.auth/github/callback`.

5. Set the variables that are not secret. Fill in your values:

   ```
   railway variable set --skip-deploys \
       EXTERNAL_URL=https://DOMAIN NO_AUTO_TLS=true PORT=8080 RAILWAY_RUN_UID=0 \
       RAILWAY_HEALTHCHECK_TIMEOUT_SEC=120 \
       GITHUB_CLIENT_ID=<from the GitHub app> GITHUB_ALLOWED_USERS=<GitHub usernames> \
       EOS_CLIENT_ID=<from eos cloud> EOS_MCP_READ_ONLY=1 \
       'EOS_MCP_DISABLED_TOOLS=eos_login_start,eos_login_complete,eos_logout,eos_object_storage_user_*' \
       EOS_MCP_MAX_RESPONSE_BYTES=120000
   ```

   Leave out `TLS_ACCEPT_TOS`, `COMPOSE_FILE`, `LOCAL_PORT`, `PASSWORD`, `LISTEN` and `DATA_PATH`: the entrypoint sets `LISTEN` from `PORT`, and the image sets `DATA_PATH=/data`. Do not set variables named like the `Dockerfile`'s build arguments (`MCP_AUTH_PROXY_VERSION` and the others under "Versions" in the README): Railway hands variables to the build, and they would replace the pinned versions.

6. Add the two secrets in the dashboard, so that they never pass through your shell's history: service, **Variables**, **New Variable**, `GITHUB_CLIENT_SECRET` and then `EOS_CLIENT_SECRET`, each pasted from the password manager. Apply them as in step 2. Then seal each one, in the three-dot menu of the variable, **Seal**, and apply that the same way. A sealed variable cannot be read again, only replaced. Railway reads `${{` in a value as a reference to another variable; a secret containing it would have to be regenerated.

7. Deploy from the checkout:

   ```
   railway up
   ```

   It uploads the checkout and streams the build and the start. The build takes a few minutes. A healthy start logs `eoscloud-mcp: 99 tools removed by ... (72 remaining)`, and the deployment becomes active once `GET /healthz` answers. If the entrypoint refuses to start, its line names the variable to fix; `railway logs --latest` shows it again later. After `railway variable set` without `--skip-deploys`, Railway deploys again by itself.

8. From your machine, check the endpoint and connect the clients:

   ```
   sh scripts/check-endpoint.sh https://DOMAIN
   ```

   Then add `https://DOMAIN/mcp` in Claude and Claude Code as described in the README under "Steps", and run the acceptance checks there, including the sign-in with a GitHub account that is not on the allow-list.

Once the repository is on GitHub, the service can deploy from it instead of from the checkout: `railway service source connect --repo <owner>/eoscloud-mcp-remote --branch main --service mcp`. Every push to `main` then deploys. Turn on **Wait for CI** in the service's settings, so that Railway deploys a push only after the CI workflow has passed.

Railway's Infrastructure as Code (`.railway/railway.ts`) could hold the settings of step 2, the volume and the variables that are not secret. It needs Node.js and Railway's `railway` npm package in the repository, so this setup does without it for now. Its older form, `railway.json`, no longer applies to new services.

## Operating it

The runbook ([operations.md](operations.md)) applies with these differences:

- **Update.** Pull the new version into the checkout and run `railway up` again, or push to `main` when the service deploys from GitHub. Railway caches build layers. For the monthly security rebuild, set `NO_CACHE=1` (`railway variable set NO_CACHE=1`, which deploys), then delete it again with `railway variable delete NO_CACHE`. Whether an uncached build on Railway also fetches the newest `debian:trixie-slim` has not been checked: the build log names the digest of the base image.
- **Rotate the eos cloud Client Credentials.** New credentials have a new Client ID as well. Change `EOS_CLIENT_ID` and the sealed `EOS_CLIENT_SECRET` in the dashboard, then click **Deploy** in the banner, so that both arrive in one deployment. Keep the old values in the password manager until the new ones work: sealed values cannot be read back.
- **Rotate the GitHub client secret.** Replace the sealed `GITHUB_CLIENT_SECRET` in the dashboard (three-dot menu, edit), then **Deploy** in the banner.
- **Add or remove a person.** `railway variable set GITHUB_ALLOWED_USERS=...`, which deploys again. As on the server, sessions that exist keep working; see "End every session" below.
- **Back up.** The schedules from step 3. A backup holds the signing keys and every session that existed then: restoring one brings back sessions that were ended since, so after "End every session" do not restore an older backup. Copying the files with `railway volume files download` while the proxy runs can catch its token store in the middle of a write; prefer Railway's backups.
- **Logs.** `railway logs` for the container log, `railway logs --latest` for a deployment that failed, `railway logs --http --json` for requests with the caller's address, `--since 1h` (or `1d`, `1w`) for a time range. Without a deployment ID they show the newest deployment only; `railway deployment list` lists the others.
- **End every session.** Delete the signing keys and the token store from the volume, then restart:

  ```
  railway volume files delete /db
  railway volume files delete /secret
  railway volume files delete /private_key.pem
  railway service restart
  ```

  Railway lets only a person, not an AI agent, run `volume files delete`.

**Someone unexpected signed in, or a secret leaked.** Keep the evidence, end every session, and stop the endpoint, in this order, and let nothing deploy until the cause is found:

1. Save the logs of every deployment of the period. `railway deployment list` shows them; for each:

   ```
   ( umask 077; railway logs <ID> --json > "$HOME/incident-railway-<ID>.log"; railway logs <ID> --http --json > "$HOME/incident-railway-http-<ID>.log" )
   ```

   Railway keeps logs only as long as your plan allows, so do this first. The HTTP log has the callers' addresses (`srcIp`).
2. Delete `/db`, `/secret` and `/private_key.pem` from the volume as above, while the deployment still runs, then stop it with `railway down`. That removes the running deployment; the volume and the variables stay. Without the files, the next start creates new keys, so no session that exists now works again.
3. If the service deploys from GitHub, disconnect it in the service's settings (**Source**), so that a push cannot start it.
4. Continue with section 6 of the runbook: delete the Client Credentials in eos cloud, create new ones, rotate the GitHub client secret, remove the person from `GITHUB_ALLOWED_USERS`, and read the saved logs. Make every change to variables without a deployment: `railway variable set --skip-deploys`, and in the dashboard **Deploy** with Alt held.
5. Deploy again only after the cause is found: `railway up`, or reconnect the source.

## Leaving Railway

The image is the same on a server, but the configuration is not:

- Write a new `.env` from `.env.example`, as in the README's "Deploy". Railway's `NO_AUTO_TLS=true` would leave the proxy without a certificate on a server without nginx, and `RAILWAY_RUN_UID` and `PORT` have no meaning there. The secrets come from the password manager, because sealed variables cannot be read.
- The address changes unless a domain of your own moves along, and with it the GitHub app's homepage and callback URL.
- The proxy issues its tokens for `EXTERNAL_URL`. With a new address everybody connects again; then there is nothing to copy. With the same domain, the sessions can move: at a time when nobody uses the endpoint, download `db`, `secret` and `private_key.pem` with `railway volume files download` and put them into the server's volume before its first start, owned by uid 10001.
