# Design: each person's own eos cloud login

Status: research of 14 December 2026, for the idea "Serve the tools over HTTP natively with per-user eos logins". Nothing here is built. It says what would have to be true, which design fits, and what eos cloud has to answer first.

## Why

On the endpoint as built, everyone who signs in acts as one shared service identity (Client Credentials). eos cloud's roles and audit log therefore cannot tell people apart: everyone on the allow-list gets the full role of the shared identity, and the audit log names only the credentials. With each person's own eos cloud login, their own roles would apply and the audit log would name them.

## What is known

Checked on 14 December 2026 in the source of `eoscloud-mcp` 0.21.1, `go-eoscloud` 0.8.1, `mcp-go` 1.6.0 and `mcp-auth-proxy` 2.11.1, and against eos cloud's public endpoints and documentation.

**eos cloud's login**

- The login server at `https://auth.eoscloud.io` is Ory Hydra. Its endpoints are `/oauth2/auth`, `/oauth2/device/auth` and `/oauth2/token`, with the scopes `openid` and `offline` (`go-eoscloud` `pkg/auth/device_flow.go`).
- It publishes no discovery document: `/.well-known/openid-configuration` and `/.well-known/oauth-authorization-server` answer 404. So whether it offers dynamic client registration, Client ID Metadata Documents or PKCE is not published.
- `eoscloud-mcp` logs in with the device flow and a public client of its own (`DefaultClientID` in `go-eoscloud` `pkg/auth/constants.go`). eos cloud's API reference site is configured for another public client with PKCE S256, so the authorization code flow with PKCE is very likely supported. That rests on the site's configuration and has not been tried.
- A token is for one organization and one Realm, chosen in a dialog during the login. `go-eoscloud` reads them from the token's `eos` claims.
- There is no read-only scope. What a token may do follows the person's roles in the Realm.
- The API's 401 names no protected-resource metadata (`WWW-Authenticate: Bearer realm=compute.eoscloud.io`).

**What Claude needs** (claude.com/docs/connectors/building/authentication)

- A 401 with `resource_metadata`, and the authorization server's metadata under `/.well-known/`, reachable from Anthropic's addresses. Claude uses the first authorization server listed.
- PKCE with S256, listed in the metadata.
- A client identity: Claude's Client ID Metadata Document (`https://claude.ai/oauth/mcp-oauth-client-metadata`), dynamic client registration, or a client ID and secret entered in the connector dialog.
- The redirect URL `https://claude.ai/api/mcp/auth_callback`, and loopback redirects on any port for Claude Code.

The MCP authorization specification also forbids a server to pass a client's token on to another service: the token Claude holds must be meant for this server.

**What the Go packages offer**

- `tools.RegisterAll(s, client)` binds one eos client to the tools when they are registered, and the client's accessors take no request context. One shared MCP server cannot switch identity per request without its own implementation of the `sdk.Client` interface.
- `mcp-go` 1.6.0 has a hook that puts each HTTP request's data into the context (`WithHTTPContextFunc`), tools per session (`AddSessionTools`), and serves the protected-resource metadata (`WithProtectedResourceMetadata`). It checks no tokens itself. Binding a session to its user (`WithSessionOwner`) arrives in 1.8.0.
- `mcp-auth-proxy` discards the upstream login's token after it has read the person's profile, so it cannot hand a per-person eos token to the tools.

## Options

### A. eos cloud's login server as the authorization server

Claude would sign in at eos cloud directly and send eos cloud's token to the endpoint. Not possible today: there is no discovery, no known way for Claude to get a client ID, and a third-party server that passed that token on to eos cloud's API would break the rule above. This only works if eos cloud serves the MCP endpoint itself, which is what the upstream idea "Ask eos cloud for a built-in HTTP transport" asks for.

### B. Our own authorization server that signs people in at eos cloud (recommended)

The service is the authorization server Claude talks to, as `mcp-auth-proxy` is today, but it sends people to eos cloud's login instead of GitHub:

1. Claude registers with the service and sends the person to it; the service sends them on to `https://auth.eoscloud.io/oauth2/auth` (authorization code with PKCE, scopes `openid offline`).
2. eos cloud asks the person to sign in and pick an organization and Realm, and returns a code; the service exchanges it for the person's eos tokens.
3. The service stores the eos refresh token, encrypted, under the person, and gives Claude a token of its own, bound to the service's URL. Nothing is passed through.
4. For each person, the service keeps one MCP server with the tools registered on a client built from that person's eos token (`RegisterAll(perPersonServer, sdk.Wrap(personClient))`), so sessions cannot cross between people.

What eos cloud has to provide: a confidential OAuth client for the service, with the authorization code grant, PKCE, refresh tokens and the service's redirect URL.

Costs and risks:

- The service holds long-lived refresh tokens that carry each person's full roles. It needs encrypted storage, and a way to end a person's access.
- Hydra can revoke a whole token chain when a refresh token is used twice. Whether eos cloud's setup does is question 5; until then, refreshes have to be one at a time per person.
- Read-only would be the service's own tool filter, because eos cloud has no read-only scope.
- One connection covers one organization and Realm.
- `mcp-auth-proxy` cannot do this without changes; it would be a fork or a small service on fosite (the OAuth library both Hydra and the proxy use).

### C. Interim: each person links their own Client Credentials

Each person creates expiring Client Credentials with a role of their own and enters them once; the service keeps one MCP server per person. Works without anything from eos cloud, but it is not the person's login (the audit log shows the credentials), and the service stores secrets. Not recommended over the shared identity unless several people need different Realms.

The device flow with `eoscloud-mcp`'s own public client would also work today without a redirect URL, but it would present a hosted service as eos cloud's own tool and invites device-code phishing. Only with eos cloud's written agreement.

## Questions for eos cloud

1. Will you publish discovery metadata (OpenID Connect or RFC 8414) and the JWKS, and what is the exact issuer?
2. Can you register a confidential client for a hosted MCP service (authorization code with PKCE, refresh tokens, our redirect URL)?
3. Does the API accept every client's token that carries the `eos` claims, or is there a list of allowed clients or an audience check? Does a third-party client get the same organization and Realm dialog?
4. Could you offer a read-only scope, or limit a client's roles?
5. What are the lifetimes of access and refresh tokens, and how do rotation and reuse detection behave?
6. Where can people revoke a third-party client's access, and is `/oauth2/revoke` available to it?
7. Are dynamic client registration, Client ID Metadata Documents, or audience binding with RFC 8707 `resource` planned?
8. Do your terms allow a third party to store people's refresh tokens?

## Next step

Ask eos cloud these questions, together with the upstream request for a built-in HTTP transport. If eos cloud builds that, option A replaces all of this. If it offers a confidential client instead, option B becomes tasks: the service, its token store, its tool filter, and a deployment next to or instead of the shared endpoint.
