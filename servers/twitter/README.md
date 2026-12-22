# Twitter / X

← [Back to project](https://github.com/magnum/emcp)

eMCP integration for the [X API v2](https://developer.x.com/en/docs/twitter-api) (users, posts, timelines, search, likes, follows, bookmarks) via `Net::HTTP` and OAuth 2.0 user context. API calls and the token exchange use `https://api.x.com/2`. `api.twitter.com` currently answers this host with a Cloudflare challenge.

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/twitter/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

## Credentials

1. Create a **Project + App** in the [X Developer Portal](https://developer.x.com/).
2. Open the app → **User authentication settings** (this section must be enabled explicitly):
   - OAuth 2.0: on
   - Type of App: **Web App, Automated App or Bot** (confidential client)
   - App permissions: **Read and write** (needed for eMCP’s default scopes)
   - Callback URI / Redirect URL — exact match:

```text
${EMCP_PUBLIC_URL}/servers/twitter/<id>/oauth_callback
```

   The auth form prints this URL. No trailing slash. `<id>` is the numeric instance id.

   - Website URL: the same public origin as `EMCP_PUBLIC_URL` (required by X for user auth)
3. Copy the **OAuth 2.0 Client ID** and **Client Secret** into `/servers/<id>/auth`, then **Save credentials**.

   Do **not** use the legacy API Key / API Secret (OAuth 1.0a) here.
4. Click **Retrieve OAuth token**.

eMCP uses authorization code + PKCE. The token response (including `refresh_token`) is stored under:

```text
storage/mcp/instances/<id>/oauth_token.json
```

### “Something went wrong / weren’t able to give access”

That message is returned by **X**, before eMCP sees the callback. Checklist:

1. Callback URI in the portal is an **exact** copy of the URL eMCP shows (scheme, host, path).
2. User authentication settings are saved (OAuth 2.0 + Web App + Website URL).
3. App permissions match requested scopes (defaults include write/like/follow/bookmark).
4. You are logged into X in the same browser; try a private window without privacy blockers.
5. Client ID is the OAuth 2.0 Client ID, not the API Key.

To debug scopes, temporarily set a minimal set:

```dotenv
TWITTER_OAUTH_SCOPES=tweet.read users.read offline.access
```

(and set App permissions to Read in the portal), then widen again once consent works.
## Environment

| Variable | Purpose |
| --- | --- |
| `TWITTER_CLIENT_ID` | OAuth 2.0 client ID |
| `TWITTER_CLIENT_SECRET` | OAuth 2.0 client secret |
| `TWITTER_TOKEN` | User access token (managed / paste) |
| `TWITTER_REFRESH_TOKEN` | Refresh token (managed) |
| `TWITTER_OAUTH_SCOPES` | Space-separated scopes. Default: read scopes + `offline.access`; write scopes added when `TWITTER_ALLOW_WRITE=true`. Only scopes listed in the X console can be requested |
| `TWITTER_ALLOW_WRITE` | Enable write tools **and** request write OAuth scopes (portal must be Read and write) |
| `TWITTER_TIMEOUT` | HTTP timeout seconds (default `30`) |

## Media

Uploads use the [X API v2 media endpoints](https://docs.x.com/x-api/media/introduction) with the same user token. The API expects `media.write`, but the X console scope list for this app does not include it. eMCP does not request that scope, because X rejects the whole login when any requested scope is missing from the app. Upload stays unavailable until the console offers `media.write`.

`twitter_media_upload` accepts an `https` `url`, or `data_base64` plus `mime_type`. Optional `media_category` is `tweet_image`, `tweet_gif`, or `tweet_video` (inferred from the MIME type). Optional `alt_text` is sent to `POST /2/media/metadata`.

Images (jpg, png, webp, gif up to 5 MB) use simple `POST https://api.x.com/2/media/upload`. Video, and GIFs over 5 MB, use chunked upload: `POST /2/media/upload/initialize`, `POST /2/media/upload/{id}/append`, `POST /2/media/upload/{id}/finalize`, then `GET /2/media/upload?command=STATUS&media_id=` until `processing_info.state` is `succeeded`.

```json
{ "url": "https://cdn.example/photo.jpg", "alt_text": "Hill above the lake" }
```

The tool returns `media_id`. Attach up to four ids on the post:

```json
{ "text": "Morning light", "media_ids": ["1880028106020515840"] }
```

Reply in the same thread. `payload` is still merged; `media_ids` is sent as `media.media_ids`:

```json
{
  "text": "Closer crop",
  "media_ids": ["1880028106020515841"],
  "payload": { "reply": { "in_reply_to_tweet_id": "1880028106020515999" } }
}
```

## Notes

- API availability and rate limits depend on your X developer **tier**.
- Replies use `twitter_tweet_create` with `payload.reply.in_reply_to_tweet_id`.

## Tools

About **23** tools. Mutations are gated by `TWITTER_ALLOW_WRITE`.

## Files

- `server.rb` — MCP tools, OAuth retrieval, auth form
- `twitter_client.rb` — HTTP client + token exchange/refresh
