# VoIP

Telephone calls through Asterisk ARI and a Go voice bridge that stays next to the PBX. The live audio path is PBX, bridge, realtime model. Grok Bot is out of band and is never on the critical path.

Phase 0 exposes `voip_list_calls` and `voip_call_status`. Both return as soon as the bridge answers. Outbound calls, the realtime session, and inbound policy come in later phases.

MCP endpoint:

```
${EMCP_PUBLIC_URL}/servers/voip/<id>/mcp
```

Bridge to emcp:

```
POST ${EMCP_PUBLIC_URL}/servers/<numeric id>/voip_events
X-Bridge-Token: <VOIP_BRIDGE_TOKEN>
X-Voip-Timestamp: <unix seconds>
X-Voip-Signature: sha256=<HMAC-SHA256(token, timestamp + "." + raw body)>
```

A timestamp more than 300 seconds off, a bad signature, or a repeated `eventId` is rejected. The body is not written to the log.

Grok Bot routine callback:

```
POST ${EMCP_PUBLIC_URL}/servers/<numeric id>/voip_callback
Authorization: Bearer <VOIP_CALLBACK_TOKEN>
```

`requestId` is accepted once, and only while that request is still pending. The auth page shows the routine text and the Auto-review Allow rule. Neither contains the token.

Empty caller and destination allowlists mean nobody. Allow write stays off until outbound calls are tested.

The bridge lives in `bridge/` and is not part of the Kamal image. Build and run it beside Asterisk:

```
cd servers/voip/bridge && go build -o voip-bridge .
```

Echo check (needs the real PBX): set `ECHO=true` in the bridge env, then from a phone dial extension 777. The bridge sends the AudioSocket frames it receives back to Asterisk. Confirm the app is registered with:

```
asterisk -rx "ari show apps"
asterisk -rx "module show like audiosocket"
```
