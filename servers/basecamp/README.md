# Basecamp

← [Back to project](https://github.com/magnum/emcp)

eMCP integration for [Basecamp](https://basecamp.com), backed by the official [`basecamp/basecamp-cli`](https://github.com/basecamp/basecamp-cli) **v0.36.0**. Also exposes the `basecamp://skill` resource.

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/basecamp/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

## Credentials (recommended: CLI credentials file)

On your local computer, sign in to Basecamp in the browser, then import the credentials file that contains both the access token and the refresh token. A pasted access token alone expires in about two weeks and cannot be renewed.

1. Find the numeric account ID (`https://3.basecamp.com/<account_id>/…` or `basecamp accounts list`).
2. On your local computer, run `BASECAMP_NO_KEYRING=1 basecamp auth login`. The command opens the browser. Sign in to Basecamp there.
3. Copy `~/.config/basecamp/credentials.json` (access token + refresh token) and paste it, with the account ID, into `/servers/<id>/auth`.
4. Save credentials. eMCP schedules a weekly CLI refresh when the credentials file is present.

**Fallback:** paste only `basecamp auth token --quiet`. That copies the access token without the refresh token, so Basecamp expires in about two weeks and you must authenticate again.

## Environment

| Variable | Purpose |
| --- | --- |
| `BASECAMP_TOKEN` | Access token (optional when credentials.json is present; synced after CLI refresh) |
| `BASECAMP_ACCOUNT_ID` | Default account ID |
| `BASECAMP_ALLOW_WRITE` | Enable write tools |
| `BASECAMP_TIMEOUT` | CLI timeout seconds (default `30`) |
| `BASECAMP_NO_KEYRING` | Forced `1` for eMCP CLI invocations (file-backed credentials) |

## Project webhooks

On the server page, **Link a project** lists Basecamp projects. Linking one runs `basecamp webhooks create` with this instance’s URL (`/servers/<id>/basecamp_events/<token>`) for `Comment` and `Message`. Unlinking deletes that Basecamp webhook. Campfire and pings are not webhook types.

**Webhooks** on the same page are the outbound URLs. eMCP forwards each accepted event as JSON:

```json
{
  "event": "basecamp.event",
  "instance": "basecamp-<id>",
  "project_id": "2085958498",
  "project_name": "The Leto Laptop",
  "kind": "comment_created",
  "basecamp": { }
}
```

`basecamp` is the payload Basecamp posted. A mention is a `<bc-attachment sgid="…">` inside `basecamp.recording.content`; the sgid contains `gid://bc3/Person/<id>`. Basecamp does not filter by person, so the receiver decides. The secret is sent as `Bearer` on the configured header. Delivery is async and a repeated Basecamp event id is posted once per webhook.

## Tools

About **49** tools (projects, todos, cards, messages, comments, chat, files, schedule, search, people, notifications, and more). Mutations are gated by `BASECAMP_ALLOW_WRITE`. Message and document text edits need the `content_version` from the read they were built on, or `overwrite` when the caller asks to replace the text.

## Files

- `server.rb` — MCP tools, auth form, `refresh_service_token!`
- `basecamp_client.rb` — thin CLI wrapper
- `skills/basecamp/SKILL.md` — vendored agent skill
