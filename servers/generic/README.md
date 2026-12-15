# Generic MCP

← [Back to project](https://github.com/magnum/emcp)

EmCP proxy for a remote MCP server. The instance speaks MCP to the URL you configure and republishes that server's tools, so a [Context](../context/README.md) can forward them with the other servers in the bundle.

Examples: `https://wrks.it/mcp` (static token) and `https://mcp.forecaster.biz/mcp` (MCP OAuth).

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/generic/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

## Authentication

| Choice | What it does |
| --- | --- |
| Authentication | `token` or `oauth`. |
| Send token | Token mode: `header` or `query`. OAuth always uses `Authorization: Bearer`. |
| Token key | Token mode only. Header name, or query parameter name. |

### Token / API key

A blank key means `Authorization` for a header and `api_key` for a query string. Paste the token only. The `Authorization` header is sent as `Bearer <token>`. Any other header name sends the raw token. The query string is appended to the MCP URL.

### MCP OAuth

Save the MCP URL with Authentication set to MCP OAuth, then use **Connect with OAuth**. EmCP:

1. Discovers protected-resource metadata (401 `WWW-Authenticate` or `/.well-known/oauth-protected-resource`)
2. Loads the authorization server metadata
3. Registers a public client when `registration_endpoint` is present (PKCE S256)
4. Stores access and refresh tokens on the instance

Expired access tokens are refreshed automatically when a refresh token and token endpoint are stored.

### Tools

Remote tools are marked as writes. They stay disabled until **Allow write** is on for this instance, because the proxy cannot tell which remote tools only read. The Context that proxies this instance also has to allow writes.

**Refresh tools** on the auth page clears the in-process tool cache and re-lists the remote catalog.

## Environment

| Variable | Purpose |
| --- | --- |
| `GENERIC_URL` | Remote MCP endpoint, for example `https://wrks.it/mcp`. |
| `GENERIC_AUTH_TYPE` | `token` or `oauth`. |
| `GENERIC_TOKEN_IN` | `header` or `query` (token mode). |
| `GENERIC_TOKEN_KEY` | Header name or query parameter. |
| `GENERIC_TOKEN` | Access token or API key. |
| `GENERIC_REFRESH_TOKEN` | OAuth refresh token (set by Connect with OAuth). |
| `GENERIC_OAUTH_CLIENT_ID` | OAuth client id from dynamic registration. |
| `GENERIC_OAUTH_CLIENT_SECRET` | Optional client secret from registration. |
| `GENERIC_OAUTH_TOKEN_URL` | Token endpoint. |
| `GENERIC_OAUTH_AUTHORIZATION_URL` | Authorization endpoint. |
| `GENERIC_OAUTH_RESOURCE` | RFC 8707 resource indicator. |
| `GENERIC_OAUTH_SCOPES` | Scopes requested at authorize time. |
| `GENERIC_ALLOW_WRITE` | Type default is `false`. The instance checkbox gates the forwarded tools. |
| `GENERIC_TIMEOUT` | HTTP timeout in seconds (default `30`). |

## Order

`ord` is an integer on every MCP server, default `0`. This type uses `-1`, so Generic is the first entry in the server-type select and in the Context "Add a server" select.
