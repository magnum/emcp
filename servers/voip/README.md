# VoIP

Telephone calls through Asterisk ARI and a Go voice bridge that runs on the PBX host. The live audio path is PBX, bridge, realtime model. Grok Bot is out of band and is never on the critical path.

The bridge opens `wss://emcp.it/servers/voip/<id>/bridge_ws` and keeps it open. emcp does not call the bridge over HTTP. `/healthz` and `/metrics` listen on `127.0.0.1:8443` only.

Phase 0 exposes `voip_list_calls` and `voip_call_status`. Both read the last state the bridge sent. They answer with `bridge_connected: false` when the socket is down.

MCP endpoint:

```
${EMCP_PUBLIC_URL}/servers/voip/<id>/mcp
```

Bridge to emcp, one JSON object per frame. The bridge sends `Authorization: Bearer <VOIP_BRIDGE_TOKEN>`. A proxy that strips that header can use the subprotocol `emcp-voip.<token>` instead. A second handshake for the same instance replaces the previous socket.

```
{"type":"hello","version":"0.1.0","activeCalls":[]}
{"type":"ping","ts":1710000000000}
{"type":"event","eventId":"evt-1","name":"call.ended","callId":"c-..."}
```

emcp answers `pong`, `policy_sync` (allowlists and whether a PIN is required, never the PIN), and `ack`. An `eventId` is accepted once. `call.ended`, `call.failed`, and `call.request` are forwarded to the Grok Bot webhook in the background. `call.started` stays in the cache.

Phase 1 is announce only. `voip_call_start` needs `mode: "announce"` and `announce_text`. `conversation` is rejected until the realtime session exists. The bridge writes an 8 kHz wav with `espeak-ng` into `/var/lib/asterisk/sounds/custom` (mounted at `/asterisk-sounds`, owned by uid 65534) and plays `sound:custom/emcp-...` while the channel stays in Stasis. `OUTBOUND_ENDPOINT_TEMPLATE` defaults to `PJSIP/{number}@trunk-uscita`. `{number}` is the E.164 digits without the leading plus. Set it to the trunk this PBX actually uses. No new inbound port is required.

Grok Bot routine callback:

```
POST ${EMCP_PUBLIC_URL}/servers/<numeric id>/voip_callback
Authorization: Bearer <VOIP_CALLBACK_TOKEN>
```

`requestId` is accepted once, and only while that request is still pending. The auth page shows the routine text, the WebSocket URL, and the Auto-review Allow rule. None of them contains the token.

Empty caller and destination allowlists mean nobody. Allow write stays off until outbound calls are tested.

The bridge lives in `bridge/` and is not part of the Kamal image. Build and run it beside Asterisk, with `network_mode: host`:

```
cd servers/voip/bridge && go build -o voip-bridge .
```

`ARI_URL=http://127.0.0.1:8088/ari`, `ARI_USER=bot1`, and the password only in the bridge env. AudioSocket listens on `127.0.0.1:9092`. `EMCP_BRIDGE_WS_URL` is the URL shown on the auth page.

Echo check, including while emcp is unreachable: set `ECHO=true`, then dial extension 777. Confirm the app with:

```
asterisk -rx "ari show apps"
asterisk -rx "module show like audiosocket"
asterisk -rx "http show status"
```

RTT from srv2 to the NAS is not filled in from a developer machine. On srv2:

```
for i in $(seq 20); do curl -o /dev/null -s -w '%{time_total}\n' https://emcp.it/up; done
```

With the bridge running and `EMCP_PUBLIC_URL=https://emcp.it`, the same samples are on `http://127.0.0.1:8443/healthz` as `emcp_rtt_ms_p50` and `emcp_rtt_ms_p95`. An MCP `initialize` against the voice context is a second sample, once that context and its key exist. Those numbers go on the "RTT srv2 → emcp.it" row of the latency budget. They are not added to a simple spoken turn.
