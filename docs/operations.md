# Operations runbook

The routine jobs for the hosted eoscloud MCP endpoint. `HOST` is the endpoint's hostname.

## The setup in brief

- One Compose service, `mcp`, defined in `compose.yaml` and built from the `Dockerfile` as the image `eoscloud-mcp-remote:local`. The Compose project is named `eoscloud-mcp-remote`.
- The configuration is in `.env` in the checkout on the server (mode 600, never committed).
- The state is in the named volume `eoscloud-mcp-remote_proxy-data`, mounted at `/data`. Check the name with `docker volume ls --filter name=proxy-data`. The volume holds:
  - `certs`: the Let's Encrypt certificate and its key;
  - `db`: the registered OAuth clients and their tokens;
  - `secret` and `private_key.pem`: the keys that sign cookies and tokens.
- Behind nginx, `.env` sets `COMPOSE_FILE=compose.yaml:compose.nginx.yaml`, so every command below works unchanged. The certificate is then nginx's, renewed the way the server renews its other certificates; `certs` stays empty, and the endpoint listens on `127.0.0.1:8080` (or on `LOCAL_PORT` from `.env`).

Run every command below in the checkout on the server unless a step says otherwise. After a change to `.env`, use `docker compose up -d`, which recreates the container with the new values; `docker compose restart` keeps the old ones.

## 1. Update

New versions are listed at https://github.com/eoscloud/eoscloud-mcp/releases and https://github.com/sigbit/mcp-auth-proxy/releases.

The CI workflow builds the image and runs the smoke test every Monday as well. When that run fails while nothing in the repository changed, an upstream source has changed: read the failed step in the Actions tab. A failed `apt-get install` of `eoscloud-mcp` usually means that the pinned version left eos cloud's apt repository, and a failed `FROM` that the image tag is gone. GitHub turns scheduled workflows off after 60 days without activity in a public repository; turn it on again in the Actions tab.

1. Read the release notes of `eoscloud-mcp` for new tools. `EOS_MCP_READ_ONLY=1` hides a new tool that is not read-only, but a new read-only tool is offered at once, and the smoke test prints the tool count, so compare it with the last count.
2. On your own machine, change the default of `EOSCLOUD_MCP_VERSION` or `MCP_AUTH_PROXY_VERSION` in the `Dockerfile`. The `eoscloud-mcp` version must be a version of the apt package, as listed by:

   ```
   curl -fsSL https://apt.eoscloud.io/eoscloud-mcp/dists/trixie/main/binary-amd64/Packages | grep '^Version:'
   ```

3. Update the section "Versions" in `README.md`.
4. Run the smoke test and compare the tool counts it prints with the last ones:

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

The Client Credentials `mcp-remote-readonly` expire on the date set when they were created. Rotate them before that date.

1. In the eos cloud console, open the settings of the same Realm, and there the team section. Choose **Create credentials**: name `mcp-remote-readonly`, a new expiry date, no roles. Copy the Client ID and the secret into the password manager; the secret is shown only once.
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
docker compose down
docker run --rm --entrypoint rm -v eoscloud-mcp-remote_proxy-data:/data eoscloud-mcp-remote:local \
  -rf /data/db /data/secret /data/private_key.pem
docker compose up -d
```

Every client then has to connect and sign in again.

## 4. Back up

The volume is small. This writes it to an archive in the current directory:

```
( umask 077
  docker run --rm --entrypoint tar -v eoscloud-mcp-remote_proxy-data:/data:ro eoscloud-mcp-remote:local \
    -czf - -C /data . > "proxy-data-$(date +%F).tar.gz" )
```

The archive holds the OAuth tokens, the signing keys and the certificate's private key. Store it like a secret, never in the repository.

To restore an archive:

```
docker compose down
docker run --rm -i --entrypoint tar -v eoscloud-mcp-remote_proxy-data:/data eoscloud-mcp-remote:local \
  -xzf - -C /data < proxy-data-YYYY-MM-DD.tar.gz
docker compose up -d
```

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

The lines of `eoscloud-mcp` itself start with `eoscloud-mcp:`. The logs rotate at 10 MB, with five files kept. Behind nginx, the proxy logs the address that nginx connects from; nginx's access log has the person's address.

On the eos cloud side, the audit log labels actions taken with Client Credentials, so calls can be traced there too, in the console or with the tool `eos_auditlog_list`.

## 6. Turn it off quickly

```
docker compose down
```

stops the endpoint; the volume stays. To cut the endpoint's access to eos cloud even if the server itself is compromised, delete the Client Credentials `mcp-remote-readonly` in the eos cloud console (Realm settings, team section). If the GitHub client secret may have leaked as well, generate a new one for the OAuth app on GitHub and delete the old one.

## 7. When Claude cannot connect

"Couldn't reach the MCP server" usually means that Claude did not find the sign-in. Check from your own machine:

```
sh scripts/check-endpoint.sh https://HOST
```

It needs `curl` and `jq`, signs in nowhere and changes nothing. What its failures mean:

- `GET /healthz` gets no answer or the certificate is not trusted: check the DNS record, the open ports 80 and 443, and the certificate in `docker compose logs mcp`. Behind nginx, `curl -s http://127.0.0.1:8080/healthz` on the server tells the two apart: if it answers, look at nginx (`nginx -t`, its error log). If `docker compose up` failed because ports 80 and 443 are taken, `COMPOSE_FILE` is missing from `.env`.
- `GET /healthz` returns 502: nginx answers, but the container does not; see `docker compose ps` and `docker compose logs mcp`.
- The certificate expires within 14 days: see "Certificates" below.
- `POST /mcp` does not answer `401`, or its `WWW-Authenticate` header has no `resource_metadata=`: the request does not reach the proxy, or something in front of it rewrites the answer.
- A URL in the metadata does not start with `https://HOST`: `EXTERNAL_URL` in `.env` is wrong.

A connector's sign-in settings cannot be changed after it was added: remove it in Claude and add it again. Anthropic's troubleshooting page is https://claude.com/docs/connectors/building/troubleshooting.

## 8. Certificates

`sh scripts/check-endpoint.sh https://HOST` fails once the certificate expires within 14 days. Normally it is renewed long before that:

- With the proxy's own certificate, the proxy renews it by itself 30 days before it expires, as long as ports 80 and 443 are reachable from the internet. The renewed certificate goes into `certs` in the volume. If the check fails, look for the failed order in `docker compose logs mcp`.
- Behind nginx, the certificate is nginx's, and certbot (or whatever got it) renews it. `certbot renew --dry-run` tests the renewal without changing anything.
