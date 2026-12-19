# Optional write endpoint

A second endpoint that offers tools which change eos cloud resources, next to the read-only one. It is off unless you turn it on, and nothing in the read-only setup changes when you do. Decide first whether you want it at all: everything under "Risks" applies.

## What it is

- A second service, `mcp-write`, from the same image (`compose.write.yaml`).
- Its own hostname, for example `mcp-write.example.com`, which nginx forwards to `127.0.0.1:8181`. It runs behind nginx only: only nginx can serve two hostnames on ports 80 and 443 of one server.
- Its own GitHub OAuth app and allow-list, its own eos cloud Client Credentials with a role, and its own volume (`proxy-data-write`), so its sessions and signing keys are separate too.
- All of its settings come from `.env.write`. Nothing in `.env` reaches it.

## The tool set

`.env.write.example` turns read-only mode off (`EOS_MCP_READ_ONLY=0` with `ALLOW_WRITE_TOOLS=1`, which the image requires for that) and narrows the tools instead. With `eoscloud-mcp` 0.21.1 it leaves 96 of the 171 tools, 44 of them read-only:

- Kept: compute (virtual machines, volumes, snapshots, templates, networks, ACLs, public IPs, port forwards, load balancers, VM and peering groups), object storage buckets, `eos_whoami` and `eos_search`.
- Left out by `EOS_MCP_ENABLED_TOOLS`: members, invitations, Client Credentials, billing, invoices, the audit log, Realms, organizations, object storage users (their tools can return S3 keys; see Security in `docs/design.md`) and the login tools.
- Removed by `EOS_MCP_DISABLED_TOOLS`: every `*_delete` tool, `eos_compute_vm_exec` (runs commands in a VM), `eos_compute_vm_push` (writes files into a VM), `eos_compute_vm_snapshot_restore` (overwrites a disk) and `eos_compute_vm_force_power_off`.

The role of the Client Credentials limits what these tools can do in eos cloud. Choose the smallest role for the job, for example Compute VM Manager. Never Realm Admin.

`sh scripts/smoke.sh` checks the shipped tool set: no login tool, no tool outside compute, buckets, `eos_whoami` and `eos_search`, and none of the removed tools. If you change the two lists in `.env.write`, check the result with `docker compose logs mcp-write`: the line `eoscloud-mcp: ... tools removed ... (N remaining)` gives the count, and the client shows the names.

## Risks

- **Text from others steers the model.** Tool output contains text that other people can write: resource names, descriptions, audit log entries. With tools that change things, such text can try to make the model change or create resources. On the read-only endpoint the worst case is misleading output; here it is a changed resource.
- **Every person on the allow-list acts as the same identity.** eos cloud's audit log shows the Client Credentials, not the person.
- **New VMs run what they are given.** `eos_compute_vm_create` takes cloud-init user data, so whoever may create a VM can also run commands on it when it first boots. Removing `eos_compute_vm_exec` and `eos_compute_vm_push` protects only the VMs that exist already.
- **A bad call costs money or breaks things.** Creating VMs, volumes or public IPs is billed. Powering off, detaching or changing a network interrupts what runs there.

So: keep the allow-list to the people who would make these changes by hand anyway, and set the client to ask before every call that changes something. Every tool carries `readOnlyHint` and `destructiveHint`, so clients can tell the kinds apart. In Claude this is the connector's per-tool permission setting; in Claude Code, do not add these tools to the allowed tools.

## Turning it on

All steps happen on the server that already runs the read-only endpoint behind nginx (`compose.nginx.yaml`).

1. In eos cloud, create Client Credentials named `mcp-remote-write` in the Realm, with an expiry date and the smallest role that does the job. Store the Client ID and secret in the password manager.
2. On GitHub, register a second OAuth app as described in the README under "What you need first", with the callback URL `https://WRITE_HOST/.auth/github/callback`.
3. Point a DNS record for `WRITE_HOST` at the server, and get a certificate for it the way nginx gets its others.
4. `cp .env.write.example .env.write && chmod 600 .env.write`, then fill it in: `EXTERNAL_URL=https://WRITE_HOST`, the GitHub app, the allow-list and the new Client Credentials. Leave the tool lists as they are unless you have decided otherwise.
5. In `.env`, add `compose.write.yaml` to `COMPOSE_FILE`: `COMPOSE_FILE=compose.yaml:compose.nginx.yaml:compose.write.yaml`. If port 8181 is taken, set `WRITE_LOCAL_PORT` in `.env` to a free port and use that port in step 6.
6. Copy `nginx.conf.example` to `/etc/nginx/conf.d/WRITE_HOST.conf`, replace `HOST` with `WRITE_HOST` and `8180` with `8181`, then `nginx -t && systemctl reload nginx`.
7. `sh scripts/preflight.sh`, which checks `.env.write` and the second server block too, then `docker compose up --build -d`. The log of `mcp-write` shows the warning `EOS_MCP_READ_ONLY is off and ALLOW_WRITE_TOOLS=1`; that is expected.
8. From another machine: `sh scripts/check-endpoint.sh https://WRITE_HOST`.
9. Add `https://WRITE_HOST/mcp` as a separate connector in Claude, and before the first chat set every tool that changes something to ask for approval.

## Turning it off

Remove `compose.write.yaml` from `COMPOSE_FILE` in `.env`, then `docker compose up -d --remove-orphans`, which stops and removes `mcp-write`. Delete the Client Credentials `mcp-remote-write` in eos cloud, which cuts its access whatever is left on the server, and remove the nginx server block and the GitHub OAuth app. `docker volume rm eoscloud-mcp-remote_proxy-data-write` removes its sessions and keys.

## Operating it

The runbook (`docs/operations.md`) applies with these changes:

- **Service, file and volume.** The service is `mcp-write`, its settings are in `.env.write`, and its volume is `eoscloud-mcp-remote_proxy-data-write`. Use that volume in the `docker run` lines of sections 3 and 4.
- **Client Credentials (section 2).** Its credentials are `mcp-remote-write`, with the role chosen in step 1 above instead of no roles.
- **Ending sessions (section 3).** Each endpoint has sessions of its own. Delete `db`, `secret` and `private_key.pem` in the volume of the endpoint whose allow-list changed.
- **An incident (section 6).** `docker compose stop` stops both endpoints. Save the log of `mcp-write` as well, to a file of its own: `( umask 077; docker compose logs --no-log-prefix mcp-write > "$HOME/incident-write-$(date +%F).log" )`. Then delete `mcp-remote-write` in eos cloud as well, and end the sessions in both volumes before `docker compose up -d` starts both again. To keep the write endpoint off afterwards, take it out of `COMPOSE_FILE` first, as under "Turning it off".
- **Updates (section 1)** rebuild both services from the same image.
