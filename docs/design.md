# Design: hosted eoscloud MCP endpoint

Status: draft of 12 December 2026, updated on 20 December 2026. The design was checked against the documentation and the source code of both programs, and the programs were run without Docker. Since 19 December, CI on GitHub builds the image and runs the smoke test with Docker and with Podman; nothing has run on a server or with a real sign-in yet. The section "Checked and not yet checked" says what rests on what.

## Goal

Make eos cloud's MCP server (`eoscloud-mcp`) usable from Claude on the web, desktop and mobile, from Claude Code, and from other MCP clients that connect to a URL, through one public HTTPS endpoint with a sign-in.

The endpoint offers the full tool set of `eoscloud-mcp`: it can list and inspect eos cloud resources, and create, change and delete them, within the role of its Client Credentials. Only the login tools and the object storage user tools stay off.

On 19 December 2026 this replaced the first version, which was read-only and had an optional second endpoint for tools that change resources (`compose.write.yaml`). One endpoint with the full tool set is what the setup is for now; the separate write endpoint and its files were removed.

## Not in the first version

- A separate eos cloud identity per person. Everyone who may sign in shares one service identity.
- High availability. It is one container on one server.

## Why a bridge is needed

- `eoscloud-mcp` (0.21.1, released on 30 November 2026) only speaks MCP over stdio. It runs as a subprocess of the MCP client and has no network listener.
- Claude's custom connectors connect from Anthropic's cloud, not from the user's device. The server must be reachable from the public internet at an HTTPS URL on port 443 and speak the Streamable HTTP transport. A server on a private network or behind a VPN does not work.
- So something has to turn stdio into Streamable HTTP, serve TLS on port 443, and require a sign-in, because the endpoint is public.

## Design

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

One container holds both programs. `mcp-auth-proxy` (https://github.com/sigbit/mcp-auth-proxy, MIT licence, 2.11.1 of 2 December 2026) starts `eoscloud-mcp` as its stdio command and serves it at `https://HOST/mcp`. It is the OAuth 2.1 authorization server that MCP clients expect, gets its certificate from Let's Encrypt, and hands the actual login to GitHub. On a server where nginx already serves ports 80 and 443, nginx holds the certificate instead; see "Behind nginx". Without a server, the same image can run on Railway; see "On Railway".

### Parts

| Part | Choice | Notes |
| --- | --- | --- |
| Server | A small Linux VM with a public IPv4 address, Docker Engine and the Compose plugin, or Podman with Docker Compose (see [podman.md](podman.md)) | Inbound TCP 80 and 443 open to the internet |
| Image | Built from the repository's `Dockerfile` on `docker.io/library/debian:trixie-slim` | `eoscloud-mcp` 0.21.1 from eos cloud's signed apt repository (Debian 13 only); the static binary `/usr/local/bin/mcp-auth-proxy` copied from `ghcr.io/sigbit/mcp-auth-proxy:2.11.1`. The official proxy image is not used as the base: it is Debian 12, runs as root and carries Node.js and Python |
| Process | `docker-entrypoint.sh` checks the configuration, then runs `mcp-auth-proxy -- eoscloud-mcp` | Non-root user without capabilities; ports 80 and 443 inside the container, which `net.ipv4.ip_unprivileged_port_start=0` in the container's own network namespace allows |
| State | A named volume at `/data` | `certs` (the certificate), `db` (OAuth clients and tokens), `secret` and `private_key.pem` (signing keys). Losing it signs every client out |
| Configuration | `.env` on the server, mode 600, never committed | `.env.example` in the repository lists every key |

### How the two programs work together

Read in the source of `mcp-auth-proxy` 2.11.1:

- The proxy starts the stdio command once, before it opens its ports, and asks it for its tool list. It serves those tools itself at `/mcp` and passes each call on. So there is one `eoscloud-mcp` process for all clients, and a change to the tool settings needs a restart.
- The child process inherits the proxy's environment. That is how the `EOS_*` keys in `.env` reach `eoscloud-mcp`. Its log output appears in the container log.
- If `eoscloud-mcp` exits with an error, the proxy exits too, and Docker's restart policy brings both back.
- The proxy does not pass on the usage instructions that `eoscloud-mcp` sends to a client when it connects. Tool names, descriptions and annotations do arrive.
- `GET /healthz` answers 200; over plain HTTP for any host name. The proxy shuts down cleanly on SIGINT only, and exits at once on SIGTERM.

### Start-up checks

The image refuses to start when:

- no sign-in is configured, or only one of the GitHub client ID and secret;
- GitHub sign-in is configured without an allow-list. This check matters most: with a GitHub app and an empty allow-list, `mcp-auth-proxy` lets every GitHub account in;
- Google or OIDC sign-in is configured (their allow-lists are unchecked);
- the eos cloud Client Credentials are missing;
- a tool list holds anything besides names, `*` and `?`, which the next check could not read the way `eoscloud-mcp` does;
- a login tool would be offered, which would let anyone who signs in attach another eos cloud identity;
- an object storage user tool would be offered, which could hand out S3 keys (see Security);
- a password shorter than 20 characters is set for any address but `http://localhost` or `http://127.0.0.1`;
- it cannot write to the data directory;
- on Railway (`RAILWAY_ENVIRONMENT_ID` is set): automatic TLS is on or certificate files are set, `EXTERNAL_URL` is not `https://`, `PORT` is not a port number, `LISTEN` is anything but `PORT` on every address, or the volume is mounted elsewhere than the data directory;
- it is given arguments, which would bypass these checks.

Started as root, which only Railway needs, the entrypoint first gives the files on the volume to uid 10001 and starts itself again as that user, without supplementary groups and with `no_new_privs`; every check and both programs run as uid 10001. Root changes owners only when the data directory is the volume, at the path Railway names (or `/data`) and with something mounted there, and only on that file system (`find -xdev`, links not followed). So a wrong `DATA_PATH` cannot hand a system directory to uid 10001, and without a volume root changes nothing.

### Configuration of the proxy

Every flag of `mcp-auth-proxy` has an environment variable, and a flag wins over its variable. An empty value counts as not set.

| Key | Value | Purpose |
| --- | --- | --- |
| `EXTERNAL_URL` | `https://HOST` | The public address, and the base of every OAuth URL. With `https://` the proxy orders a certificate for that host; with `http://` it serves plain HTTP |
| `TLS_ACCEPT_TOS` | `1` | Accepts Let's Encrypt's terms. With an `https://` address the proxy does not start without it |
| `NO_AUTO_TLS` | `true`, only behind nginx | Set by `compose.nginx.yaml`. No certificate and no port 443, although `EXTERNAL_URL` starts with `https://` |
| `DATA_PATH` | `/data` | The volume |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | From the GitHub OAuth app | Its callback URL is `https://HOST/.auth/github/callback` |
| `GITHUB_ALLOWED_USERS` | The GitHub usernames that may sign in | Comma-separated, compared exactly. Never empty |
| `PASSWORD` | Only in local runs | Password login on localhost. The proxy has no lockout against repeated guesses |

### Configuration of eoscloud-mcp

| Key | Value | Purpose |
| --- | --- | --- |
| `EOS_CLIENT_ID`, `EOS_CLIENT_SECRET` | Client Credentials of the service identity | Turns on the client-credentials flow. These tokens are kept in memory only |
| `EOS_MCP_READ_ONLY` | `0` | Keeps the tools that create, change and delete resources. `1` would remove every tool that is not read-only, which in 0.21.1 leaves 74 of 171 tools |
| `EOS_MCP_DISABLED_TOOLS` | `eos_login_start,eos_login_complete,eos_logout,eos_object_storage_user_*` | Removes the three login tools. With client credentials they do nothing useful, and a shared endpoint must not offer them; the image refuses to start if one would be offered. Also removes the six object storage user tools (see Security); the image refuses to start if one of them would be offered, and `scripts/preflight.sh` checks it before a deploy. That leaves 162 of 171 tools in 0.21.1, a number worked out from the tool lists |
| `EOS_MCP_ENABLED_TOOLS` | unset | Optional. Keeps only matching tools, for example `eos_compute_*,eos_object_storage_*,eos_whoami,eos_search` |
| `EOS_MCP_MAX_RESPONSE_BYTES` | `120000` | The default is 262144 (256 KiB). Claude's hosted apps accept about 150,000 characters per tool result |
| `EOS_MCP_ALLOW_LOCAL_FILES` | unset | Keeps `eos_compute_vm_push` from reading files on the server |

### Behind nginx

On a server where nginx already serves ports 80 and 443, nginx terminates TLS with its own certificate and forwards to the container. The container then serves plain HTTP on 127.0.0.1 only (`compose.nginx.yaml`, with `nginx.conf.example` as nginx's server block). Read in the source of `mcp-auth-proxy` 2.11.1, and tested as described under "Checked and not yet checked":

- `NO_AUTO_TLS=true` keeps the proxy from ordering a certificate and from opening port 443, although `EXTERNAL_URL` starts with `https://`. Without it, and without `TLS_ACCEPT_TOS`, the proxy does not start.
- The proxy builds every OAuth URL from `EXTERNAL_URL`, never from the request's host or scheme, so `EXTERNAL_URL` stays `https://HOST`. Its cookies are marked `Secure` because of that `https://`, which suits a browser that only talks to nginx over HTTPS.
- MCP answers can be streams of server-sent events, so nginx must not buffer them and must not close a stream that is quiet for a while (`proxy_buffering off`, a long `proxy_read_timeout`).
- The proxy does not trust forwarded headers (`TRUSTED_PROXIES` is unset), so its log shows the address that nginx connects from. nginx's access log has the person's address.

### On Railway

Railway builds the same `Dockerfile` and runs the image as one service, with HTTPS on its edge; [railway.md](railway.md) has the steps and what is weaker than on a server. From Railway's documentation of 16 December 2026, unless a point names another source:

- Railway refuses to build a `Dockerfile` with a `VOLUME` instruction. Its documentation does not say so; Railway's support forum does, with the errors "The `VOLUME` keyword is banned in Dockerfiles. Use Railway volumes instead." and "dockerfile invalid: docker VOLUME at Line 61 is not supported, use Railway Volumes" (station.railway.com, questions `build-from-dockerfile-error-the-volume-8a90b885` and `railway-observatory-volume-data-recovery-20428aeb`). In the first, the error came from a Compose file used as the Dockerfile, in which Railway's staff pointed to the word. Whether the check also matches comments is not known. So the image declares no volume, and the word stays out of the `Dockerfile` altogether; Compose mounts its named volume on `/data` all the same.
- Railway mounts its volumes as root. An image with another user cannot write to them unless the container starts as root, `RAILWAY_RUN_UID=0`. The entrypoint uses that only to hand `/data` to uid 10001 (see "Start-up checks").
- The domain sends traffic to the port given when it is created (`railway domain --port 8080`), and the deploy health check goes to the port in `PORT`; both are 8080. The entrypoint sets `LISTEN=:$PORT`, and `NO_AUTO_TLS=true` keeps the proxy on plain HTTP as behind nginx. The service's settings name `/healthz` as the health check, which the proxy answers for Railway's host name `healthcheck.railway.app` too.
- Railway's per-service configuration file, `railway.json`, is deprecated, new services cannot use it, and it stops being read on 1 January 2027. Its successor, `.railway/railway.ts`, needs Node.js; so the guide sets the health check and the restart policy in the dashboard.
- A deployment is stopped with SIGTERM. The proxy then exits at once; its token store, bbolt, has written every change to disk before answering, so nothing is lost but requests in flight.
- A service with a volume has one instance and a short downtime on each deploy.

### With Podman

The same image and Compose files run under Podman, with Docker Compose as the provider of `podman compose`; [podman.md](podman.md) has the setup. Where Podman differs, checked against its source and issue tracker on 16 December 2026:

- Docker lowers `net.ipv4.ip_unprivileged_port_start` to 0 in every container with its own network namespace; Podman leaves the kernel's 1024. As uid 10001 without capabilities, the proxy could then not listen on 80 and 443. `compose.yaml` sets the value itself, which changes nothing under Docker and nothing outside the container.
- buildah, Podman's builder, writes OCI images by default and leaves `SHELL` out of them: older versions ignore it, so `RUN` would lose `-eux`. Every `RUN` sets it itself.
- Images that Docker Compose builds through Podman's API are named `docker.io/library/…` unless the name has a registry, and `podman run` may not find them by the short name; the images are named `localhost/eoscloud-mcp-remote:…`. The proxy image is pulled by its digest alone, which is what Docker uses anyway when a reference has both, and the entrypoint's mode is set in a `RUN`; Podman 3.2 and older refused one or the other, and every builder reads these.
- podman-compose reads `!override` from version 1.4 on; it cannot run the scripts, which read `config --format json` and `ps --status`. Docker Compose can, and `podman compose` (from Podman 4.7 on) prefers it. Docker Compose 5.1.0 alone uses a Docker client that refuses an API older than 1.44 (later releases accept 1.40 again); Podman's compatible API reports 1.41 up to 5.7 and 1.44 from 5.8 on. So that one release does not work with older Podman.
- Rootless, the host's own `ip_unprivileged_port_start` decides whether ports 80 and 443 can be published; preflight checks it.
- Podman accepts the `json-file` log driver but writes its own format, and honours `max-size` without `max-file`: at 10 MB it truncates the log.
- `restart: unless-stopped` brings the container back after a reboot only from Podman 5.8.2 on, with `podman-restart.service`; before, that service starts only `restart: always` containers (5.8.0 and 5.8.1 had a bug there). The policy stays `unless-stopped`, so that an endpoint stopped on purpose, as in the incident steps, stays stopped.

## Two sign-ins, kept apart

1. **Client to proxy.** OAuth 2.1 with PKCE (S256). The client registers itself with the proxy (`/.idp/register`) and sends the person to the proxy's sign-in page. The proxy sends them on to GitHub and lets in only the usernames in `GITHUB_ALLOWED_USERS`. Requests without a valid token get a 401 whose `WWW-Authenticate` header points to `/.well-known/oauth-protected-resource`, which is how clients find the sign-in. Access tokens are valid for up to 24 hours. Each renewal also hands out a new refresh token valid for another 30 days, so a session that is used at least once every 30 days does not end by itself.
2. **Server to eos cloud.** The OAuth2 client-credentials flow with one dedicated set of Client Credentials. They are created in the settings of one Realm (team section, **Create credentials**) with a name, an expiry date and roles. This design gives them the smallest role that does the job, for example Compute VM Manager to manage virtual machines; Realm Admin only if that is really intended. The role, not the tool list, is the limit of what the endpoint can change. The secret is shown once. eos cloud labels actions taken with Client Credentials in its audit log.

The second identity is shared: whoever passes the first sign-in can do what the service identity can do. That is why the role matters most: it is the one limit that applies to every person on the allow-list.

## Security

- **Public surface.** Ports 80 and 443 stay open to the whole internet. Limiting them to Anthropic's address range (160.79.104.0/21) is not an option: the sign-in page must be reachable from the person's browser, Let's Encrypt checks the domain from its own addresses, and all connector traffic comes from that one range whichever Claude user it belongs to, so the range says nothing about who is calling. The sign-in is the control.
- **The allow-list.** An empty `GITHUB_ALLOWED_USERS` means everyone. The start-up check and the acceptance check with a foreign GitHub account guard against that.
- **Least privilege.** Credentials for one Realm with the smallest role that does the job, no login tools, no object storage user tools, no access to local files. The tool set covers compute and object storage, and also the audit log, billing, invoices, members, invitations, Client Credentials, Realms and organizations, with tools that change them; what the identity may actually do there follows its role. `EOS_MCP_ENABLED_TOOLS` narrows the set if wanted, and `EOS_MCP_READ_ONLY=1` turns it back into the read-only set.
- **Keys in object storage user answers.** Two of the read-only tools, `eos_object_storage_user_get` and `eos_object_storage_user_list`, return eos cloud's object storage user unfiltered, and the SDK's model of it has `access_key` and `secret_key`. Only the reset call is known to fill `secret_key`. If get or list fill it too, everyone on the allow-list could read S3 keys that write to buckets. So `.env.example` leaves all six object storage user tools out (`eos_object_storage_user_*`; create and reset hand out keys by design), the image refuses to start if one of them would be offered, `scripts/preflight.sh` checks the same before a deploy, and they stay out until eos cloud confirms that get and list never return the secret.
- **Secrets.** Only in `.env` on the server (or in sealed variables on Railway) and in a password manager. Not in the repository, not on the board, not in a URL. Both programs share one container, so each can read the other's environment.
- **Text from others steers the model.** Tool output contains text that other people can write: resource names, descriptions, audit log entries. Such text can try to make the model change, create or delete resources.
- **Every person on the allow-list acts as the same identity.** eos cloud's audit log shows the Client Credentials, not the person.
- **New VMs run what they are given.** `eos_compute_vm_create` takes cloud-init user data, so whoever may create a VM can also run commands on it when it first boots. `eos_compute_vm_exec` runs commands in a VM that exists, and `eos_compute_vm_push` writes files into it.
- **A bad call costs money or breaks things.** Creating VMs, volumes or public IPs is billed. Deleting, powering off, detaching or changing a network interrupts what runs there, and a deleted resource or a restored snapshot cannot be undone.
- **Approval per call.** Keep the allow-list to the people who would make these changes by hand anyway, and set the client to ask before every call that changes something. Every tool carries `readOnlyHint` and `destructiveHint`, so clients can tell the kinds apart. In Claude this is the connector's per-tool permission setting; in Claude Code, do not add these tools to the allowed tools.
- **Ending access.** The allow-list is checked only at sign-in. Removing a username stops new sign-ins, but a session that exists keeps working: its access token for up to 24 hours, and through renewal for as long as it is used at least once every 30 days. So removing someone also needs this step: to end every session at once, delete `db`, `secret` and `private_key.pem` from the volume and restart. Deleting the Client Credentials in eos cloud cuts the endpoint's access whatever happens on the server.
- **Expiry.** The Client Credentials expire on the date set when they are created. The runbook holds the date and the rotation steps.

## Clients

- **Claude on the web, desktop and mobile.** Add `https://HOST/mcp` as a custom connector under Customize > Connectors, with OAuth as the sign-in and "Register automatically" as the way Claude identifies itself: the proxy supports automatic client registration and not Claude's published identity. On Team and Enterprise plans an Owner adds it under Organization settings > Connectors, and members then connect. One connector serves all of Claude's apps. Claude accepts about 150,000 characters per tool result and waits up to 240 seconds per tool call.
- **Claude Code.** `claude mcp add --transport http eoscloud https://HOST/mcp`, then `/mcp` to sign in.
- **Others.** `mcp-auth-proxy` lists Claude, Claude Code, ChatGPT, GitHub Copilot and Cursor as verified clients. Its documentation says that ChatGPT needs the MCP server to implement tools named `search` and `fetch`. `eoscloud-mcp`'s tools are named `eos_*`, so ChatGPT is not part of the first version.

## Checked and not yet checked

Read in the documentation on 12 December 2026:

- What Claude requires of a custom connector (support.claude.com and claude.com/docs/connectors).
- eos cloud's Client Credentials and Realm roles, and the installation of `eoscloud-mcp` (docs.eoscloud.io).
- The options and verified clients of `mcp-auth-proxy` (sigbit.github.io/mcp-auth-proxy).

Read in the source code on 12 December 2026 (`eoscloud-mcp` 0.21.1, `mcp-auth-proxy` 2.11.1):

- `eoscloud-mcp` serves stdio only, starts without credentials, and takes the client-credentials flow when `EOS_CLIENT_ID` and `EOS_CLIENT_SECRET` are set.
- Its tool filters: read-only mode keeps the 74 read-only tools and the login tools, and `EOS_MCP_DISABLED_TOOLS` removes login tools too. Without read-only mode it offers all 171.
- Everything under "How the two programs work together", the proxy's paths and token lifetimes, the content of its data directory, and its behaviour with an empty GitHub allow-list.

Run on 13 December 2026 without Docker, with the real binaries of both programs, the entrypoint and nginx 1.22.1 in front with a test certificate:

- Compose merges `compose.nginx.yaml` into a single port on 127.0.0.1 and `NO_AUTO_TLS=true`, also when `.env` names the file in `COMPOSE_FILE`.
- Through nginx, a client registered itself, signed in with the password, approved the consent page and got a token, then listed the 74 read-only tools and called one. An event stream (`GET /mcp`) stayed open.

Reviewed on 14 December 2026 by three independent reviews (image and Compose, tests and CI, documentation), each against the source of both programs and with the real binaries. Their findings were fixed: the start-up checks above were tightened and tried with 17 configurations, a local run and the smoke test got Compose projects of their own, the endpoint behind nginx moved to port 8180, the proxy image is pinned to its digest and the apt key to its fingerprint, and the runbook's incident, backup and rotation steps were completed.

A second round of two reviews on the same day (code and scripts, documentation) found that the smoke test's reference configuration could not start, so its refusal cases passed for the wrong reason; the smoke test now checks that the reference starts and that each refusal is the entrypoint's. The tool lists are limited to names, `*` and `?`, where shell and Go patterns agree; the short-password rule covers every address but localhost; the incident steps keep the logs; and the object storage user tools are left out (see Security). The start-up checks were tried with 30 configurations.

On 16 December 2026, Railway support was added and tried the same way, with the real binaries and a stand-in for Docker that runs them as uid 10001, or as root on a volume that belongs to root and already holds files: started as root, both programs ran as uid and gid 10001 without supplementary groups and with `no_new_privs`, the files on the volume went to uid 10001 while the target of a link on it kept its owner, the health check answered on `PORT`, and each Railway setting that would not work stopped the start with its own message. Two reviews on the same day (code and scripts, documentation) found that `railway.json` is deprecated, that the step as root could change owners outside the volume, and that some Railway settings got through; `railway.json` was dropped for dashboard settings, the step as root only touches a mounted volume at Railway's path, and the start-up checks were tried with 82 configurations, the risky ones with stand-ins for `find`, `chown` and `chmod`. With the drop to uid 10001, its group, its `exec`, `no_new_privs`, the `LISTEN` default or the walk over the volume's files taken out of the entrypoint, the smoke test failed.

Built and run in CI since 19 December 2026, when the repository moved to GitHub (https://github.com/nezhar/eoscloud-mcp). GitHub Actions on Ubuntu 24.04 builds the image with Docker and with Podman 4.9.3, run rootless by the runner's own user, and `scripts/smoke.sh` passes with both through Docker Compose 2.38.2, 39 checks each: the tool lists of the read-only setup of that time (74 read-only, 96 in the write profile, 171 unrestricted, 72 after the settings in `.env`), the sign-in gate, the entrypoint's refusals of unsafe settings, the Compose files with their hardening options (read-only root filesystem, no capabilities, `no-new-privileges`) and, with Podman, the sysctl for ports 80 and 443, the setup behind nginx, and the start as root on a volume as on Railway. A container started with `podman run` answers `/healthz` as well. Before that, the work was done in a workspace without a Docker engine.

On 19 December 2026, the local endpoint was reached from a VibePod container on `vibepod-network` (`compose.vibepod.yaml`, still with the read-only tool set): registration, password sign-in, token, `initialize` (`eoscloud-mcp` 0.21.1), 72 read-only tools, and `eos_whoami` worked, with curl and with Claude Code as a connector. Every tool that needs a Realm (`eos_compute_vm_list`, `eos_realm_list`, `eos_organization_list`, `eos_compute_stats`) failed with `resolving realm from token: JWT token missing eos.realm claim`; `eos_whoami` does not ask eos cloud.

On 20 December 2026 that was settled: the organization API creates Client Credentials for an organization or for a Realm (`assignment_type`), and the failing ones were evidently assigned to the organization. New credentials created in the Realm's team section carry the claim: with them, `eos_compute_stats` answered from eos cloud, through the full tool set of 162 tools on the same local endpoint. `eoscloud-mcp` takes the Realm only from the token, even though the compute API names it in the path (`/v1/{realm_id}/...`).

The full tool set of the same day (162 tools with `.env.example`, `EOS_MCP_READ_ONLY=0`) was run on 20 December 2026 through the same local endpoint, with Claude Code as the client and Realm credentials that held every Realm role, `realm:admin` included:

- Claude Code listed 162 tools, none of them a login or object storage user tool.
- Worked, each checked afterwards with a read: creating, updating and deleting a network; creating an ACL and a rule, attaching it to a network, deleting it; creating, growing and deleting a standard and a local volume; reserving and releasing public IPv4 addresses; creating and deleting a VM group; `eos_search` and the audit log.
- Refused by eos cloud: creating a VM (`compute.vms.errors.createNotAvailable`) and a bucket (`objectStorage.buckets.errors.createNotAvailable`). netcup said on 14 December 2026 that the free Friends & Family environment has no capacity for new VMs; the `_actions` of a block or district show beforehand whether a resource can be created there. So `eos_compute_vm_create`, `eos_compute_vm_exec`, `eos_compute_vm_push` and the other VM and bucket tools are still untried.
- Refused by eos cloud for Realm credentials: listing and deleting the organization's Client Credentials (`forbidden`).
- The audit log records each change with `identity_type: client` and the credentials' name, not the person who signed in, and does not record refused calls. Every network gets a default public IPv4 and IPv6 address for outgoing traffic, which can be neither attached to a VM nor deleted without the network.

Still open; the local check and the deployment settle these:

1. That a real sign-in from Claude on the web and from Claude Code against a deployed endpoint works.
2. That credentials with a smaller role than Realm Admin can do what the tools offer within it, and nothing beyond it.
3. That the VM and bucket tools work, once eos cloud has capacity again.
4. That the automatic certificate works in this container setup.
5. That the image runs with rootful Podman, and that the endpoint comes back after a reboot.
6. That Railway builds the image and runs it as described in [railway.md](railway.md): root start with `RAILWAY_RUN_UID=0`, the volume, the health check, and `setpriv` inside Railway's runtime.

## Later options

- **A separate eos identity per person.** `eoscloud-mcp` exports its tools as a Go package (`go.eoscloud.io/eoscloud-mcp/pkg/tools`), which a Go service can register on its own mcp-go server with a client built for each person. That removes the shared identity. Its design is in [per-user-login.md](per-user-login.md): it needs an OAuth client from eos cloud, whose login server publishes no discovery document today.
- **Upstream.** Ask eos cloud for a built-in HTTP transport with each person's own token; no such request existed on 14 December 2026.
- **A fixed token instead of OAuth.** A plain stdio-to-HTTP bridge with a bearer token works where Claude's dialog offers request headers. Anthropic's documentation describes those as a beta for a limited set of organizations, so this design does not depend on them.

## Decisions to confirm

| Decision | Default in this design |
| --- | --- |
| Hostname | To be chosen; written `HOST` here |
| TLS | The proxy's own Let's Encrypt certificate; nginx in front where nginx already runs on the server |
| Where it runs | Any VM that meets the requirements (an eos cloud VM is fine), with Docker or Podman, or Railway ([railway.md](railway.md)) |
| Sign-in to the proxy | GitHub, with one allowed username |
| Scope in eos cloud | One Realm, the smallest role that does the job |
| Tool set | All tools but the login and object storage user tools (decided 19 December 2026); narrowed with `EOS_MCP_ENABLED_TOOLS` if wanted |
| Repository name | `eoscloud-mcp-remote` |

## Sources

- eoscloud-mcp: https://github.com/eoscloud/eoscloud-mcp (README and source at v0.21.1), https://docs.eoscloud.io/products/howtos/eoscloud-mcp-installation/, https://docs.eoscloud.io/platform/tooling/eoscloud-mcp-userguide/
- eos cloud: https://docs.eoscloud.io/platform/concepts/client_credentials/, https://docs.eoscloud.io/platform/concepts/realms/
- mcp-auth-proxy: https://github.com/sigbit/mcp-auth-proxy (README and source at v2.11.1), https://sigbit.github.io/mcp-auth-proxy/docs/quickstart, https://sigbit.github.io/mcp-auth-proxy/docs/configuration, https://sigbit.github.io/mcp-auth-proxy/docs/oauth-setup, https://sigbit.github.io/mcp-auth-proxy/docs/client-integration
- Claude: https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp, https://claude.com/docs/connectors/building, https://claude.com/docs/connectors/building/authentication, https://claude.com/docs/connectors/custom/add-unlisted, https://code.claude.com/docs/en/mcp
