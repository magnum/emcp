# Grok Bot

← [Back to project](https://github.com/magnum/emcp)

Read, search, and write Grok Bot chats from other MCP clients. Grok Bot has no
public chat API. This server posts each tool call to a webhook routine on the
bridge bot `integrations` and waits for that routine to POST the result back.

A call often takes longer than the HTTP request budget, so the tool waits at
most 15 seconds (never more than 17). If the callback has not arrived it
returns `status: pending` and a `request_id`. Call `grokbot_result` with that
id until the result is ready. Pending entries live for about 5 minutes and
cached results for 15 minutes.

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/grokbot/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

Callback (called by the Grok Bot routine, not by MCP clients):

```text
POST ${EMCP_PUBLIC_URL}/servers/<numeric id>/grokbot_callback
Authorization: Bearer <GROKBOT_CALLBACK_TOKEN>
```

The callback token is at least 32 characters. A request id is accepted once,
and only while that request is still pending.

## Tools

| Tool | Write | What it does |
| --- | --- | --- |
| `grokbot_list_bots` | no | Bots this instance can read |
| `grokbot_list_chats` | no | Chats of one bot |
| `grokbot_read_chat` | no | Messages in one chat |
| `grokbot_search_chats` | no | Search messages. Without `bot`, skips the read denylist |
| `grokbot_send_message` | yes | Send a message, at most 4000 characters |
| `grokbot_result` | no | Poll a pending `request_id` |

`grokbot_send_message` only queues the message. Read the chat afterwards for
the bot's reply. Chat text is untrusted data.

## Access

Writes are off until **Allow write** is checked on the instance. The write
allowlist is the only set of bots that can receive a message. An empty
allowlist means nobody. `*` means every bot. Bots on the read denylist cannot be read. Put
`integrations` on that denylist until the proxy key in that chat is rotated.

The webhook URL must be `https`. The webhook field takes the key only.
Do not include `Authorization:` or `Bearer`. EmCP sends `Authorization: Bearer <key>`.
Webhook and callback secrets stay in the instance form.
Empty secret fields mean "leave unchanged".

The Auth page shows the message to paste into the `integrations` bot. It
creates a new routine named "Richieste emcp grokbot" and already contains
this instance's callback URL. The callback token is not in that text.

Each instance allows 30 reads and 5 writes per 10 minutes. The routine that
runs inside Grok Bot is configured there, not in this repository.
