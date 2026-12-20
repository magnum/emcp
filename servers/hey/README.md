# HEY

← [Back to project](https://github.com/magnum/emcp)

EmCP integration for [HEY](https://hey.com) email and related tools, backed by the official [`basecamp/hey-cli`](https://github.com/basecamp/hey-cli) **v1.15.0**. Also exposes the `hey://skill` resource (official CLI agent skill plus EmCP tool mapping).

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/hey/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

## Credentials (recommended: CLI credentials file)

On your local computer, sign in to HEY in the browser, then import the credentials file that contains both the access token and the refresh token. A pasted access token alone expires in about two weeks and cannot be renewed.

1. On your local computer, run: `mkdir -p "$HOME/hey-emcp" && HOME="$HOME/hey-emcp" HEY_NO_KEYRING=1 hey auth login`  
   The command opens the browser. Sign in to HEY there. The separate folder keeps this server session apart from the HEY login already stored on the computer.
2. Copy `credentials.json` (access token + refresh token) and `install_id` from that login, then paste them into `/servers/<id>/auth`.
3. Save credentials. EmCP schedules a weekly `hey auth refresh` when the credentials file has a refresh token.

**Fallback:** paste only `hey auth token --quiet`. That copies the access token without the refresh token, so HEY expires in about two weeks and you must authenticate again.

Do not copy the laptop Keychain session onto the server. HEY binds a refresh token to the install id and revokes it if another install presents it.

Credentials are stored via the HEY CLI config volume (`HOME=/rails/storage/home` in Docker).

## Environment

| Variable | Purpose |
| --- | --- |
| `HEY_ALLOW_WRITE` | Enable write tools (`true` / `false`) |
| `HEY_TIMEOUT` | CLI timeout seconds (default `60`) |
| `HEY_NO_KEYRING` | Set in the image (`1`) so the CLI uses file storage in Docker |
| `HEY_NONINTERACTIVE` | Set by the client (`1`) so the CLI never prompts |

## Tools

The catalog follows hey-cli's noun-first commands: boxes, labels, collections, workflows, clips, snippets, search, contacts and contact groups, The Screener, threads, individual messages, drafts, shared links, bundles, calendars/events, todos, habits, time tracking, journal, account settings, notifications, recycling, and redelivery. Mutations are `write: true` and gated by `HEY_ALLOW_WRITE`. `hey_message_delete` removes individual messages; use `hey_trash` for a whole thread. `hey_attachment_save` writes the file under the server storage directory and returns that path.

For `hey_compose` / `hey_reply` / `hey_forward`, prefer the `paragraphs` array (Markdown, one idea per item). The CLI converts Markdown to HEY rich text. Use `message_html` or `as_html` only for raw HTML. `draft: true` saves instead of sending. `from` on compose/draft edit picks a sender from `hey_account_senders`.

Use box item `id` for seen/move/label/trash. Use `topic_id` for thread read/reply/forward/share.

`hey_recordings` remains as a deprecated alias of `hey_events`.

## Files

- `server.rb` — MCP tools and auth form
- `hey_client.rb` — thin CLI wrapper
- `skills/hey/SKILL.md` — vendored agent skill
