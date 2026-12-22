# Slack

← [Back to project](https://github.com/magnum/emcp)

eMCP integration for one [Slack workspace](https://docs.slack.dev/reference/methods). The connector signs in as a user, so MCP tools can read and act on the conversations that user can access.

Each Slack server instance stores its own workspace token. To connect another workspace, create another server of type Slack.

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/slack/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

## Credentials

1. Create a Slack app at [api.slack.com/apps](https://api.slack.com/apps).
2. Add this Redirect URL under OAuth & Permissions. Slack requires HTTPS:

   ```text
   ${EMCP_PUBLIC_URL}/servers/slack/<id>/oauth_callback
   ```

3. Add these **User Token Scopes**. The MCP tools use the user token.

   Read: `channels:history`, `channels:read`, `groups:history`, `groups:read`, `im:history`, `im:read`, `mpim:history`, `mpim:read`, `users:read`, `users:read.email`, `users.profile:read`, `search:read`, `files:read`, `reactions:read`, `pins:read`, `team:read`, `usergroups:read`, `emoji:read`, `bookmarks:read`

   Write, when this instance may change the workspace: `chat:write`, `channels:write`, `groups:write`, `im:write`, `mpim:write`, `reactions:write`, `pins:write`, `files:write`, `bookmarks:write`, `usergroups:write`, `users.profile:write`

4. Subscribe to the bot event `app_mention`. Slack adds the bot scope `app_mentions:read`. The bot display name is the handle people tag, for example `@eMCP`. Invite that bot to each channel where a mention should count. After changing scopes or events, reinstall the app to the workspace.

5. Optional: turn on Token Rotation. Access tokens then expire after 12 hours, and eMCP renews them from the refresh token.
6. Paste the Client ID, Client Secret, and Signing Secret in `/servers/<id>/auth`, then choose **Retrieve OAuth token**.
7. eMCP stores the user token. A pasted token must start with `xoxp-`.
8. Copy the Request URL from the server page and paste it into Event Subscriptions. Save the Signing Secret first. Slack verifies the URL with a signed challenge.

`SLACK_OAUTH_SCOPES` overrides the default user scopes. Use a comma-separated list.

## Incoming webhooks

Slack posts `app_mention` to:

```text
POST ${EMCP_PUBLIC_URL}/servers/<id>/slack_events
```

eMCP checks `X-Slack-Signature` with the Signing Secret and ignores a request older than five minutes. A mention from another workspace is ignored when Workspace ID is set.

Webhooks are **off** until Enabled is ticked on the server page. Configure one or more hooks there. The secret is stored encrypted and is not shown again.

| Option | Default | Meaning |
| --- | --- | --- |
| Enabled | off | Nothing is sent until this is on |
| Channel ids | empty | Whitelist of channel ids. Empty allows every channel that matches the types |
| Channel types | public and private channels | `channel`, `group`, `mpim`, and/or `im` |
| When | mention | Slack only delivers mentions of this app, so Always and Mention both forward those mentions. Word sends only when `consider_words` matches. Mention and Word together send when either one matches. Leave every box unticked and nothing is sent |
| Words | `bot` | Comma-separated, case-insensitive, whole word. Used when When includes Word |

Payload:

```json
{
  "event": "messages.received",
  "instance": "slack-12",
  "webhook_id": 1,
  "chat_id": "C01234567",
  "chat_title": "general",
  "chat_type": "channel",
  "team_id": "T01234567",
  "messages": [
    {
      "message_id": "Ev01234567",
      "timestamp": "2026-12-22T13:00:00Z",
      "sender_id": "U01234567",
      "sender_name": "Ada",
      "text": "<@U0BOT> ciao",
      "mentions_owner": true,
      "matched_words": [],
      "match_reason": "mention",
      "team_id": "T01234567",
      "ts": "1797946800.000100",
      "thread_ts": null
    }
  ]
}
```

The receiver gets `Authorization: Bearer <secret>` unless Secret header names another header. `Send test` posts `webhook.test`. The same Slack `event_id` is forwarded once per hook. Channel and sender names are filled in when the user token can read them.

## Tools

Typed tools cover auth, conversations, users, search, messages, reactions, and channel membership.

- `slack_api_read` calls a read-only Web API method.
- `slack_api_call` calls any other method and stays disabled until writes are enabled.

OAuth token methods cannot be called from MCP.

## Environment

| Variable | Purpose |
| --- | --- |
| `SLACK_CLIENT_ID` | Slack app client ID |
| `SLACK_CLIENT_SECRET` | Slack app client secret |
| `SLACK_SIGNING_SECRET` | Slack app signing secret for `app_mention` requests |
| `SLACK_TEAM_ID` | Optional workspace ID hint |
| `SLACK_TOKEN` | User access token |
| `SLACK_REFRESH_TOKEN` | Refresh token when rotation is enabled |
| `SLACK_OAUTH_SCOPES` | Optional comma-separated user scopes |
