# Operations runbook

The routine jobs for the hosted eoscloud MCP endpoint. `HOST` is the endpoint's hostname.

## The setup in brief

- One Compose service, `mcp`, defined in `compose.yaml` and built from the `Dockerfile` as the image `localhost/eoscloud-mcp-remote:local`. The Compose project is named `eoscloud-mcp-remote`.
- The configuration is in `.env` in the checkout on the server (mode 600, never committed).
- The state is in the named volume `eoscloud-mcp-remote_proxy-data`, mounted at `/data`. Check the name with `docker volume ls --filter name=proxy-data`. The volume holds:
  - `certs`: the Let's Encrypt certificate and its key;
  - `db`: the registered OAuth clients and their tokens;
  - `secret` and `private_key.pem`: the keys that sign cookies and tokens.
- Behind nginx, `.env` sets `COMPOSE_FILE=compose.yaml:compose.nginx.yaml`, so every command below works unchanged. The certificate is then nginx's, renewed the way the server renews its other certificates; the volume has no `certs`, and the endpoint listens on `127.0.0.1:8180` (or on `LOCAL_PORT` from `.env`).

On Railway instead of a server, read "Operating it" in [railway.md](railway.md) first: it lists what differs from the steps below.

Run every command below in the checkout on the server unless a step says otherwise. After a change to `.env`, use `docker compose up -d`, which recreates the container with the new values; `docker compose restart` keeps the old ones.

With Podman, write `podman` for `docker` ([podman.md](podman.md)). Before Podman 5.8.2 the endpoint does not come back by itself after a reboot of the server: run `podman compose up -d` after each one.

## 1. Update

New versions are listed at https://github.com/eoscloud/eoscloud-mcp/releases and https://github.com/sigbit/mcp-auth-proxy/releases.

The CI workflow builds the image and runs the smoke test every Monday as well. When that run fails while nothing in the repository changed, an upstream source has changed: read the failed step in the Actions tab. A failed `apt-get install` of `eoscloud-mcp` usually means that the pinned version left eos cloud's apt repository, and a failed `FROM` that the pinned image digest is gone. GitHub turns scheduled workflows off after 60 days without activity in a public repository; turn it on again in the Actions tab.

1. Read the release notes of `eoscloud-mcp` for new tools. Every new tool is offered at once, including tools that create, change or delete, unless `EOS_MCP_DISABLED_TOOLS` matches it; the role of the Client Credentials still limits what it can do. The smoke test prints the tool count, so compare it with the last count, and add a new tool to `EOS_MCP_DISABLED_TOOLS` if it should stay off.
2. On your own machine, change the default of `EOSCLOUD_MCP_VERSION` or `MCP_AUTH_PROXY_VERSION` in the `Dockerfile`. The `eoscloud-mcp` version must be a version of the apt package, as listed by:

   ```
   curl -fsSL https://apt.eoscloud.io/eoscloud-mcp/dists/trixie/main/binary-amd64/Packages | grep '^Version:'
   ```

   With a new `MCP_AUTH_PROXY_VERSION`, set `MCP_AUTH_PROXY_DIGEST` to the digest of the new tag, which this prints in its line `Digest:`:

   ```
   docker buildx imagetools inspect ghcr.io/sigbit/mcp-auth-proxy:NEW_VERSION
   ```

   Without Docker, `skopeo inspect --raw docker://ghcr.io/sigbit/mcp-auth-proxy:NEW_VERSION | sha256sum` prints the same digest, without `sha256:`.

   If the build stops with "eos cloud's apt key changed", eos cloud has a new signing key. Check the new fingerprint against eos cloud's documentation or announcement before you change `EOSCLOUD_APT_KEY_FINGERPRINT`.

3. Update the section "Versions" in `docs/reference.md`.
4. On your own machine, run the smoke test and compare the tool counts it prints with the last ones:

   ```
   sh scripts/smoke.sh
   ```

5. Commit and push, and wait until the CI run of the push passes. Then on the server:

   ```
   git pull
   docker compose up --build -d
   docker compose logs --since 5m mcp | grep 'tools removed'
   curl -s https://HOST/healthz
   ```

   The log line ends in `(N remaining)`, and `/healthz` prints `{"status":"ok"}`.

The proxy reads the tool list once when it starts, so every change to the tool settings (`EOS_MCP_*` in `.env`) needs `docker compose up -d` as well.

Once a month, rebuild without a version change to pick up Debian's security updates (for example of `ca-certificates`). `--pull` fetches the newest `debian:trixie-slim`, and `--no-cache` installs the packages again instead of reusing the layer from the last build:

```
docker compose build --pull --no-cache
docker compose up -d
```

## 2. Rotate the eos cloud Client Credentials

Expires on: ____

The Client Credentials `mcp-remote` expire on the date set when they were created. Rotate them before that date.

1. In the eos cloud console, open the settings of the same Realm, and there the team section. Choose **Create credentials**: name `mcp-remote`, a new expiry date, and the same role as the old set. Copy the Client ID and the secret into the password manager; the secret is shown only once.
2. On the server, put them into `EOS_CLIENT_ID` and `EOS_CLIENT_SECRET` in `.env`, then:

   ```
   docker compose up -d
   ```

3. From a client, call `eos_whoami`. It must show `"auth_flow": "client-credentials"` and the new Client ID, which shows that the container has the new values.
4. Then ask for the virtual machines (`eos_compute_vm_list`). It must return a list, possibly empty, and no error. This is the step that tests the new secret: `eos_whoami` only repeats the Client ID from `.env` and never asks eos cloud, and `eoscloud-mcp` fetches a token only when a tool first needs one. If the call fails, put the old values back into `.env` and run `docker compose up -d` again; they work until step 5.
5. In the console, delete the old set of credentials.
6. Write the new expiry date into the line "Expires on" above and into your calendar.

## 3. Add or remove a person

1. Edit `GITHUB_ALLOWED_USERS` in `.env`: comma-separated GitHub usernames, spelled exactly as GitHub shows them, upper and lower case included. Never leave it empty; the image refuses to start then, because the proxy would let every GitHub account in.
2. Apply it:

   ```
   docker compose up -d
   ```

3. If you removed someone, also end every session as described below. Without that step the removed person's clients keep working.

These facts come from the source of `mcp-auth-proxy` 2.11.1 and of the OAuth library it uses (fosite 0.49.0):

- The allow-list is checked only when someone signs in.
- An access token stays valid for up to 24 hours. The client then renews it with its refresh token, without a new check, and every renewal hands out a new refresh token that is valid for another 30 days.
- So a session ends by itself only after 30 days without use. Removing a name stops new sign-ins, but a client that is used regularly stays signed in for good.

To end every session at once, delete the token store and the signing keys and keep the certificate:

```
docker compose stop
docker run --rm --entrypoint rm -v eoscloud-mcp-remote_proxy-data:/data localhost/eoscloud-mcp-remote:local \
  -rf /data/db /data/secret /data/private_key.pem
docker compose up -d
```

Every client then has to connect and sign in again.

## 4. Back up

The volume is small. This stops the endpoint for a moment, so that the token store is not written to while it is copied, and writes the archive to your home directory, outside the checkout:

```
docker compose stop
( umask 077
  docker run --rm --entrypoint tar -v eoscloud-mcp-remote_proxy-data:/data:ro localhost/eoscloud-mcp-remote:local \
    -czf - -C /data . > "$HOME/proxy-data-$(date +%F).tar.gz" )
docker compose start
```

The archive holds the OAuth tokens, the signing keys and the certificate's private key. Store it like a secret, never in the repository.

To restore an archive, on the same server or a new one with the checkout and `.env` in place:

```
docker compose build
docker compose down
docker run --rm -i --entrypoint tar -v eoscloud-mcp-remote_proxy-data:/data localhost/eoscloud-mcp-remote:local \
  -xzf - -C /data < "$HOME/proxy-data-YYYY-MM-DD.tar.gz"
docker compose up -d
```

`docker compose build` comes first, because the restore runs in the image. `docker run` creates the volume if it does not exist yet; Compose then warns that the volume "already exists but was not created by Docker Compose", which is harmless.

Without a backup, a lost volume means that every client signs in again and the proxy orders a new certificate. Let's Encrypt limits how often the same certificate is issued, so do not throw the volume away casually.

## 5. Logs

```
docker compose logs --since 1h mcp
```

The proxy writes one JSON line per request. A request with a valid token carries the signed-in user as `subject`: the GitHub username, or `password_user` with the password login. To see who called the endpoint:

```
docker compose logs --no-log-prefix --since 24h mcp \
  | grep '^{' | jq -c 'select(.subject) | {time, subject, method, path, status}'
```

The lines of `eoscloud-mcp` itself start with `eoscloud-mcp:`. The logs rotate at 10 MB, with five files kept (with Podman: one file, truncated at 10 MB). Behind nginx, the proxy logs the address that nginx connects from; nginx's access log has the person's address.

On the eos cloud side, the audit log labels actions taken with Client Credentials, so calls can be traced there too, in the console or with the tool `eos_auditlog_list`.

## 6. Someone unexpected signed in, or a secret leaked

Work through every step. Starting the endpoint again before step 4 lets everyone who was signed in back in, because sessions survive a restart.

1. Save the log, then stop the endpoint. `stop` keeps the containers, so their logs stay too, and the volume:

   ```
   ( umask 077; docker compose logs --no-log-prefix mcp > "$HOME/incident-$(date +%F).log" )
   docker compose stop
   ```

2. Cut the access to eos cloud whatever else is wrong: delete the Client Credentials `mcp-remote` in the eos cloud console (Realm settings, team section).
3. Find out what happened: who signed in, from the saved log, and what was called in eos cloud, from the audit log in the console. Look at the time before the incident too. The query of section 5, on the saved log:

   ```
   grep '^{' "$HOME/incident-YYYY-MM-DD.log" | jq -c 'select(.subject) | {time, subject, method, path, status}'
   ```

   The log goes back at most 50 MB (section 5). Behind nginx, its access log has the addresses.
4. End every session: delete `db`, `secret` and `private_key.pem` from the volume as in section 3. Run only the `docker run ... rm` line there; the endpoint is stopped already.
5. Fix the cause: remove the person from `GITHUB_ALLOWED_USERS` (section 3), and rotate every secret that may have leaked: the GitHub client secret (section 9) and the eos cloud Client Credentials (section 2, step 1).
6. Put the new Client Credentials into `.env`, then `docker compose up -d`, and check with `eos_whoami` and `eos_compute_vm_list` as in section 2.

To take the endpoint off the internet without investigating, step 1 is enough. Behind nginx, also remove or disable the server block for `HOST` and reload nginx, so that nothing answers at `https://HOST`.

## 7. When Claude cannot connect

"Couldn't reach the MCP server" usually means that Claude did not find the sign-in. Check from your own machine:

```
sh scripts/check-endpoint.sh https://HOST
```

It needs `curl` and `jq`, signs in nowhere and changes nothing. What its failures mean:

- `GET /healthz` gets no answer or the certificate is not trusted: check the DNS record, the open ports 80 and 443, and the certificate in `docker compose logs mcp`. Behind nginx, `curl -s http://127.0.0.1:8180/healthz` on the server (or the port in `LOCAL_PORT`) tells the two apart: if it answers, look at nginx (`nginx -t`, its error log). If `docker compose up` failed because ports 80 and 443 are taken, `COMPOSE_FILE` is missing from `.env`.
- `GET /healthz` returns 502: nginx answers, but the container does not; see `docker compose ps` and `docker compose logs mcp`.
- The certificate expires within 14 days: see "Certificates" below.
- `POST /mcp` does not answer `401`, or its `WWW-Authenticate` header has no `resource_metadata=`: the request does not reach the proxy, or something in front of it rewrites the answer.
- A URL in the metadata does not start with `https://HOST`: `EXTERNAL_URL` in `.env` is wrong.

A connector's sign-in settings cannot be changed after it was added: remove it in Claude and add it again. Anthropic's troubleshooting page is https://claude.com/docs/connectors/building/troubleshooting.

## 8. Certificates

`sh scripts/check-endpoint.sh https://HOST` fails once the certificate expires within 14 days. Normally it is renewed long before that:

- With the proxy's own certificate, the proxy renews it by itself 30 days before it expires, as long as ports 80 and 443 are reachable from the internet. The renewed certificate goes into `certs` in the volume. If the check fails, look for the failed order in `docker compose logs mcp`.
- Behind nginx, the certificate is nginx's, and certbot (or whatever got it) renews it. `certbot renew --dry-run` tests the renewal without changing anything.

## 9. Rotate the GitHub client secret

GitHub lets an OAuth app have more than one client secret at a time, so the endpoint keeps working while you switch.

1. On GitHub: Settings, Developer settings, OAuth Apps, the app of this endpoint. Choose **Generate a new client secret** and copy it into the password manager.
2. On the server, put it into `GITHUB_CLIENT_SECRET` in `.env`, then:

   ```
   docker compose up -d
   ```

3. Test it with a fresh sign-in: in a private browser window, open `https://HOST/.auth/login` and sign in with a GitHub account on the allow-list; any other account ends on the page "Access Denied". With a working secret the browser ends on `https://HOST/` showing `{"error":"Unauthorized"}`, which is expected there, because a browser holds no token for the endpoint. A wrong secret ends on the page "Authentication failed"; then check `.env` before you go on.
4. On GitHub, delete the old client secret.

Sessions that exist keep working throughout: they hold the proxy's tokens, not GitHub's.
