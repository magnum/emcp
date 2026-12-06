# emcp · server `voip` — conversazione telefonica in tempo reale con mario

Spec di implementazione per un agente di coding (Cursor) e guida di setup del centralino per Antonio.
Repo: `magnum/emcp` (commit letto: `2a1f1cc`, 4 dic 2026). Versione spec: **0.3** · 6 dic 2026.

> **Regola d'oro: la conversazione dal vivo non aspetta mai Grok Bot.**
> Il turno di Grok Bot (webhook → routine → callback) dura **da alcuni secondi ad alcuni minuti**.
> Per questo si usa solo per compiti lunghi o che richiedono giudizio, e sempre fuori banda:
> la voce dice "me ne occupo, ti arriva su WhatsApp" e va avanti.

---

## 1. Sintesi

- **Il problema.** Grok Bot lavora a turni (tool MCP e webhook) e non può tenere aperto uno stream audio. Il vecchio ponte *chatter* mandava ogni frase a Grok Bot in modo asincrono, e le risposte arrivavano dopo minuti.
- **L'approccio.** Un **voice bridge** (Go, sullo stesso host del centralino) termina l'audio e lo inoltra in streaming a un **modello speech-to-speech realtime**: primario **xAI Grok Voice** (`wss://api.x.ai/v1/realtime`), alternativa OpenAI `gpt-realtime`. VAD lato server e barge-in.
- **Gli strumenti veloci.** L'agente vocale ha un **suo livello di tool veloce**: function call → bridge → un client MCP caldo e in pool verso `https://emcp.it` (un **context dedicato "voce"**: calendario, Home Assistant, note, ricerca, WhatsApp con conferma). Ogni tool ha un timeout di 1,5 s (al massimo 4 s, con frase di riempimento) e una cache a TTL breve sulle letture. Così la maggior parte delle richieste si chiude **dentro la chiamata, senza Grok Bot**.
- **Grok Bot, solo fuori banda.** Il server emcp `voip` espone tool MCP con cui Grok Bot avvia, guida e chiude le chiamate e inietta contesto. I comandi scendono al bridge su una **WebSocket persistente aperta in uscita dal bridge verso emcp**. Gli eventi (`call.request`, `call.ended`) vanno da emcp alla routine webhook di Grok Bot, con lo stesso schema già usato da `grokbot_callback`.
- **Obiettivo di latenza.** Dalla fine del parlato del chiamante al primo audio di risposta: **p50 ≤ 800 ms, p95 ≤ 1200 ms**. Per una risposta che passa da un tool veloce: **p50 ≤ 1,8 s, p95 ≤ 3 s**, con una frase di riempimento entro 400 ms. Il RTT srv2 → NAS va misurato in fase 0 e sommato al budget dei soli tool.

### 1.1 Topologia verificata (dicembre 2026)

| Nodo | Dove | Ruolo |
| --- | --- | --- |
| **Centralino** | `srv2.m6i.it`, VPS Hetzner, IPv4 `95.217.216.213` | FreePBX **17.0.33.4**, Asterisk **22.8.2**. Moduli AudioSocket (`app_audiosocket`, `chan_audiosocket`, `res_audiosocket`) già caricati. ARI abilitato e in ascolto **solo** su `127.0.0.1:8088` (HTTP) e `127.0.0.1:8089` (HTTPS), non esposto. Utente ARI **`bot1`** (lettura/scrittura; la password sta nell'`.env` del bridge, mai nel codice né in git). |
| **Voice bridge** | **stesso host `srv2`**, docker-compose con `network_mode: host` | ARI a `http://127.0.0.1:8088/ari`. Server AudioSocket in ascolto su **`127.0.0.1:9092`**. Percorso media tutto in localhost: **niente WireGuard**. |
| **Interfaccia web FreePBX** | `https://pbx.m6i.it`, proxy Cloudflare | Resta così, proxied. Il bridge **non la usa**. Il proxy Cloudflare non trasporta SIP/RTP, quindi **non va disattivato** per questa integrazione: l'IP pubblico di `pbx.m6i.it` è diverso da `95.217.216.213` ed è il comportamento atteso. |
| **emcp** | NAS di Antonio, in casa dietro NAT, pubblicato come `https://emcp.it` | Rails, server `voip`, context "voce", endpoint WSS di controllo, webhook verso Grok Bot. |

Flussi di rete (nessuna nuova porta in ingresso su srv2 o sul NAS):

1. **Media (critico, localhost):** Asterisk ⇄ bridge, ARI e AudioSocket su `127.0.0.1`.
2. **Voce del modello (critico, in uscita):** bridge ⇄ `wss://api.x.ai/v1/realtime` (o OpenAI), porta 443.
3. **Fast tool (non nel turno vocale semplice):** bridge → `https://emcp.it/context/<id-voce>/mcp` (HTTPS streamable, client caldo).
4. **Controllo (non nel percorso audio):** il bridge apre e tiene una **WebSocket in uscita** `wss://emcp.it/servers/voip/<id>/bridge_ws`, autenticata con il bridge token, con heartbeat e riconnessione automatica. I tool MCP (`voip_call_start`, `say`, `inject_context`, `hangup`, …) spingono i comandi su questo socket e ricevono ack ed eventi. **Niente porte in ingresso sul bridge, niente callback HTTP verso srv2.**
5. **Grok Bot (fuori banda):** emcp → routine webhook; la routine risponde su `https://emcp.it/servers/<id>/voip_callback` (già pubblico).

Da srv2, in uscita, serve solo la **443** (emcp.it, API del modello) oltre al SIP/RTP del trunk già aperto. Il NAS non apre porte nuove: `emcp.it` è già pubblicato.

### 1.2 Lezioni da *chatter*

| Cosa è andato storto in chatter | Come lo evita questa architettura |
| --- | --- |
| Ogni frase faceva un giro completo nel turno asincrono di Grok Bot, che impiega minuti | Il loop vocale (VAD, LLM, voce) gira tutto nel modello realtime. Grok Bot non sta mai nel percorso critico |
| Si accumulavano attese (STT, poi richiesta HTTP, poi turno del bot, poi TTS) senza streaming | Lo streaming è continuo su connessioni persistenti: TCP AudioSocket verso il PBX e WebSocket verso il modello |
| Silenzio mentre si aspettava | Frase di riempimento entro 400 ms, timeout rigidi sui tool, poi si passa a fuori banda |
| Non si poteva interrompere | Barge-in: con `speech_started` si svuota la coda in uscita e si tronca la risposta |
| Il bot doveva "fare tutto" | Divisione netta: l'agente vocale risponde e usa i tool veloci, Grok Bot fa solo i compiti lunghi |
| Nessuna misura | Metriche per turno (p50/p95) esposte dal bridge e controllate nei criteri di accettazione |
| Un collo di bottiglia verso casa avrebbe fatto cadere la chiamata | Se il NAS o emcp.it non rispondono, la conversazione col modello continua; i tool dicono che non sono disponibili e i comandi riprendono alla riconnessione del socket |

---

## 2. Architettura

```mermaid
flowchart LR
  subgraph SRV2["srv2.m6i.it — VPS Hetzner 95.217.216.213"]
    subgraph PBX["FreePBX 17.0.33.4 / Asterisk 22.8.2"]
      TRUNK[Trunk SIP / DID] --> DP[Dialplan → Stasis emcp-voip]
      EXT[Interno 7xx] --> DP
      DP <-->|ARI REST + WS eventi<br/>solo 127.0.0.1:8088| ARI[(ARI bot1)]
      EM[externalMedia<br/>TCP AudioSocket slin16<br/>127.0.0.1:9092]
    end
    subgraph BR["voice bridge (Go, docker, network_mode: host)"]
      CTL[Controllo chiamate<br/>ARI client localhost]
      MED[Media pump<br/>frame 20 ms, barge-in]
      RT[Sessione realtime<br/>WS persistente]
      FT[Fast tools<br/>MCP caldo + cache TTL breve]
      CTRL[Client WSS in uscita<br/>heartbeat, reconnect]
      MET["/healthz /metrics solo 127.0.0.1"]
    end
    CF["pbx.m6i.it<br/>solo UI, proxy Cloudflare<br/>il bridge non la usa"]
  end

  subgraph MODEL["Modello S2S realtime"]
    XAI[xAI Grok Voice<br/>wss://api.x.ai/v1/realtime]
  end

  subgraph NAS["NAS in casa, dietro NAT — https://emcp.it"]
    VS[server voip<br/>servers/voip]
    CTX[context 'voce'<br/>calendar · HA · note · WA]
    WS[WSS /servers/voip/:id/bridge_ws]
    CB[POST /servers/:id/voip_callback]
  end

  subgraph GB["Grok Bot (mario)"]
    RTN[Routine webhook<br/>'Chiamate emcp voip']
    MCPC[Client MCP<br/>context personale]
  end

  ARI <--> CTL
  EM <-->|audio full-duplex, localhost| MED
  MED <--> RT <-->|audio + eventi + function call| XAI
  RT -->|function call| FT -->|HTTPS streamable, keep-alive| CTX
  CTRL <-->|wss outbound, comandi + ack + eventi| WS
  WS --- VS
  VS -->|webhook Bearer, async| RTN
  RTN -->|risposta, minuti| CB --> VS
  MCPC -->|voip_call_start / inject / hangup| VS
  VS -->|push sul WSS del bridge| CTRL
  CTL --- CTRL
```

**Percorso critico (sincrono, non passa dal NAS):** PBX ⇄ bridge ⇄ modello.
**Percorso tool (sincrono ma degradabile):** bridge → context "voce" su emcp.it. Se il NAS è irraggiungibile, la chiamata col modello **continua** e l'agente dice che i servizi non sono disponibili.
**Controllo (asincrono rispetto all'audio):** bridge apre il WSS verso emcp; emcp ci spinge i comandi MCP e riceve eventi. Da emcp, gli eventi per Grok Bot partono sulla routine webhook, come prima.
**Niente porte in ingresso nuove** su srv2 o sul NAS.

---

## 3. Componenti e stack

| Componente | Responsabilità | Scelta primaria | Alternative |
| --- | --- | --- | --- |
| Centralino | Trunk, DID, interni; consegna il canale ad ARI | **FreePBX 17.0.33.4 / Asterisk 22.8.2 su srv2** (già verificato) | 3CX, provider cloud: vedi §7.5, solo come nota |
| Trasporto media | Audio full-duplex persistente su localhost | ARI `POST /channels/externalMedia` con `transport=tcp`, `encapsulation=audiosocket`, `format=slin16`, `external_host=127.0.0.1:9092` | `udp/rtp` (`format=ulaw`/`alaw`), `websocket/none` (chan_websocket), app `AudioSocket()` da dialplan |
| Voice bridge | Controllo ARI, media pump, sessione realtime, fast tools, policy in cache, metriche, client WSS verso emcp | **Go** su srv2, coerente con `servers/whatsapp/bridge` | Node/TypeScript (`ari-client`, `ws`) |
| Modello | VAD, comprensione, risposta, voce, function calling | **xAI Grok Voice** `grok-voice-latest`, `audio/pcm` a 16 kHz, transport `binary` | OpenAI `gpt-realtime` (`audio/pcmu` oppure PCM a 24 kHz con resampling); Gemini Live; STT+LLM+TTS, più lento e complesso |
| Fast tools | Azioni brevi durante la chiamata | Context emcp "voce" via MCP streamable HTTPS verso `emcp.it`, cache a TTL breve sulle letture | Endpoint `/servers/<code>/<id>/mcp` diretti |
| Controllo emcp ↔ bridge | Comandi MCP, ack, eventi, policy in ingresso | **WSS in uscita** dal bridge verso `/servers/voip/<id>/bridge_ws` | — nessuna API HTTP in ingresso sul bridge |
| Server emcp `voip` | Tool MCP per Grok Bot, policy, socket del bridge, relay degli eventi, callback | `servers/voip/` (Ruby, STI `McpServer`) sul NAS | — |
| Grok Bot | Compiti lunghi, consegna dei risultati su WhatsApp o chat, guida delle chiamate | Routine webhook "Chiamate emcp voip" più MCP | — |

### 3.1 Codec e campionamento

- **Primario, senza transcodifica lato bridge.** Asterisk transcodifica dal trunk (G.711 A-law, tipico in Italia, oppure µ-law) a **slin16** (PCM 16 bit little-endian, 16 kHz). Ogni frame AudioSocket vale 20 ms, cioè 640 byte, tipo `0x12`. Al modello va `audio/pcm` con `rate:16000` e `transport:"binary"`, così i byte passano come sono in entrambe le direzioni. *Da verificare in fase 0:* che l'endianness del PCM di xAI sia little-endian (la documentazione dice "raw PCM").
- **OpenAI.** Accetta `audio/pcm` solo a 24 kHz, quindi serve un resampling 16k↔24k, oppure si usa `format=ulaw` + `audio/pcmu` (8 kHz, qualità telefonica).
- **Uscita verso il PBX.** Il modello manda chunk di dimensione arbitraria: il bridge li ritaglia in frame da 640 byte e li **cadenza ogni 20 ms** con un piccolo buffer di 2-3 frame. Mandarli più velocemente del tempo reale fa crescere la coda e rompe il barge-in.

---

## 4. Budget di latenza (fine del parlato → primo audio)

| Tratto | Obiettivo | Note |
| --- | --- | --- |
| Pacchettizzazione PBX → bridge (frame da 20 ms) | 20 ms | AudioSocket su TCP **localhost** (`127.0.0.1:9092`): niente rete tra i due |
| Bridge → modello (rete, upload continuo) | 20-60 ms | srv2 è una VPS Hetzner in UE; WS già aperta prima dell'answer (*pre-warm*) |
| VAD: silenzio per chiudere il turno | 350-500 ms | `silence_duration_ms` 400 (valore da tarare); è la voce più grande |
| Primo audio del modello (TTFB) | 200-350 ms | Con `reasoning.effort: none` per la voce (parametro xAI) |
| Modello → bridge → PBX → telefono | 60-100 ms | Buffer di uscita di 2-3 frame; il tratto bridge↔PBX è locale |
| **Totale turno semplice** | **≈ 650-1000 ms → obiettivo p50 ≤ 800, p95 ≤ 1200** | **Non passa dal NAS** |
| Turno con tool veloce: frase di riempimento | ≤ 400 ms dopo la function call | Il modello dice "un attimo…" mentre il tool gira |
| RTT srv2 → emcp.it (NAS in casa) | **non ancora misurato da srv2** | Solo nei fast tool e nel controllo, non nel turno vocale. Il bridge, con `EMCP_PUBLIC_URL`, campiona `GET /up` e pubblica `emcp_rtt_ms_p50` e `emcp_rtt_ms_p95` su `http://127.0.0.1:8443/healthz`. Da srv2: `for i in $(seq 20); do curl -o /dev/null -s -w '%{time_total}\n' https://emcp.it/up; done`. L'`initialize` MCP del context "voce" si misura quando quel context esiste. Non allargare il turno vocale semplice con questo numero. |
| Cache letture (TTL 5-15 s) | 0-5 ms se hit | Calendario, stato HA, elenco eventi del giorno: un hit evita il RTT verso casa |
| Tool veloce (MCP caldo, miss di cache) | p50 ≤ 700 ms + RTT NAS, timeout 1,5 s (fino a 4 s su allowlist) | Timeout o NAS giù → "lo faccio fare a mario e ti scrivo", oppure "adesso non raggiungo i servizi" |
| **Totale turno con tool** | **p50 ≤ 1,8 s, p95 ≤ 3 s** | Ricalcolare dopo la misura del RTT; se il NAS è lento, allargare un po' il timeout solo sui tool in allowlist, non sul turno vocale |
| Percorso Grok Bot | **secondi o minuti** | Mai nel percorso critico |

Accorgimenti:

- Aprire la WebSocket del modello e mandare `session.update` **prima** dell'answer (per le chiamate in uscita, appena il canale squilla).
- Tenere connessioni HTTP keep-alive e una sessione MCP già inizializzata verso emcp.it.
- Cache a TTL breve (5-15 s, configurabile) per i tool di sola lettura più usati; invalidare dopo una scrittura sullo stesso oggetto.
- Niente DNS sincrono nel percorso media: `external_host=127.0.0.1:9092`.
- Il WSS di controllo si apre all'avvio del bridge e si riallaccia da solo; non entra nel budget del turno vocale.

---

## 5. Implementazione: layout dei file (convenzioni del repo)

Convenzioni ricavate dal repo (file citati in §12):

- Ogni integrazione è una sottoclasse STI di `McpServer` in `servers/<code>/server.rb`, registrata con `Emcp.register_integration(...)`.
- I tool si dichiarano con `define_tool(name:, description:, properties:, required:, write:)` dentro `configure_tools`, e si risponde con `api_response { ... }`.
- I campi credenziali stanno in `auth_fields`, con `apply_credentials`, `credential_env_keys` e `persist_credentials!`.
- Le callback autenticate sono route `member` (o sotto `/servers/<type_code>/<id>`) in `config/routes.rb` con un controller in `app/controllers/mcp_servers/<code>/`. Usano `skip_forgery_protection`, un confronto a tempo costante (`Emcp.secure_equals`) e un limite di dimensione.
- I bridge esterni si autenticano con un token condiviso, come WhatsApp (`X-Bridge-Token`). Qui il token autentica l'handshake del WSS.

```
servers/voip/
  server.rb              # Emcp::Servers::Voip::Server < ::McpServer, server_id "voip"
  client.rb              # invio comandi sul WSS del bridge connesso, attesa ack
  bridge_registry.rb     # una connessione viva per istanza, heartbeat, coda comandi
  policy.rb              # allowlist, PIN, orari, limiti; esposta anche in cache al bridge
  event_relay.rb         # eventi arrivati dal WSS → routine Grok Bot (Bearer)
  request_store.rb       # richieste call.request pendenti (Rails.cache, TTL 15 min)
  README.md
  bridge/                # servizio Go, deployato su srv2 (non nell'immagine di emcp)
    go.mod  main.go
    config.go            # env
    ari.go               # REST + WS eventi ARI verso 127.0.0.1:8088
    audiosocket.go       # server TCP su 127.0.0.1:9092: UUID(0x01), slin16(0x12), DTMF, hangup
    call.go              # macchina a stati della chiamata
    realtime/            # interfaccia Model + adattatori xai.go, openai.go
    fasttools.go         # client MCP streamable HTTPS in pool, allowlist, timeout, cache TTL
    control.go           # client WSS in uscita verso emcp, heartbeat, reconnect, coda eventi
    metrics.go           # istogrammi; /metrics e /healthz solo su 127.0.0.1
    *_test.go
    Dockerfile  docker-compose.example.yml
app/controllers/mcp_servers/voip/
  bridge_sockets_controller.rb  # upgrade WSS /servers/voip/:id/bridge_ws
  callbacks_controller.rb       # Grok Bot → emcp
config/routes.rb           # nello scope /servers/:type_code/:id (o member equivalente):
                           #   get  "bridge_ws",     to: "mcp_servers/voip/bridge_sockets#show", as: :voip_bridge_ws
                           #   post "voip_callback", to: "mcp_servers/voip/callbacks#create",    as: :voip_callback
                           #   (niente voip_events HTTP: gli eventi viaggiano sul WSS)
config/settings.yml        # servers.voip: allow_write: false, timeout: 10, max_chars: 30000
.env.example               # variabili VOIP_*
README.md                  # aggiungere "VoIP (Asterisk ARI + bridge realtime)" alla lista delle integrazioni
test/servers/voip_server_test.rb
test/servers/voip_policy_test.rb
test/servers/voip_bridge_registry_test.rb
test/controllers/mcp_servers/voip/bridge_sockets_controller_test.rb
test/controllers/mcp_servers/voip/callbacks_controller_test.rb
```

Il bridge **non** va nell'immagine di emcp (il NAS): va deployato su **srv2**, accanto ad Asterisk. Il `Dockerfile` resta in `servers/voip/bridge/`. Un job CI è opzionale.

L'endpoint WSS è un upgrade HTTP dedicato (token sull'handshake). Non usare Action Cable verso il client Go: il protocollo Action Cable è scomodo da un servizio esterno. Un controller che fa l'upgrade (per esempio con `websocket-driver`, già in ecosistema Rails) è sufficiente. Una sola connessione viva per istanza: un secondo handshake con lo stesso token sostituisce il precedente (il bridge si è riallacciato).

### 5.1 Campi dell'istanza (`auth_fields`) e variabili

| Campo / env | Tipo | Significato |
| --- | --- | --- |
| `VOIP_BRIDGE_TOKEN` | password, ≥ 32 | Token condiviso: handshake del WSS (`Authorization: Bearer` o protocollo `emcp-voip.<token>`) e confronto a tempo costante. Vuoto in form = non cambiare |
| `VOIP_GROKBOT_WEBHOOK_URL` | text, https | Webhook della routine "Chiamate emcp voip" |
| `VOIP_GROKBOT_WEBHOOK_AUTH` | password | Solo la chiave: emcp aggiunge `Bearer` (come `grokbot_webhook_auth`) |
| `VOIP_CALLBACK_TOKEN` | password, ≥ 32 | Bearer che la routine usa verso `/voip_callback` |
| `VOIP_CALLER_ALLOWLIST` | text | E.164 separati da virgola, per esempio `+393355495324`. Vuoto = nessuno |
| `VOIP_DEST_ALLOWLIST` | text | Numeri chiamabili in uscita. Vuoto = nessuno. Mai `*` di default |
| `VOIP_INBOUND_PIN` | password | PIN DTMF per i chiamanti non in allowlist (opzionale) |
| `VOIP_HOURS` | text | Per esempio `mon-fri 08:00-20:00; sat 09:00-13:00` (Europe/Rome) |
| `VOIP_MAX_CALL_SECONDS` | int | Default 600 |
| `VOIP_MAX_CALLS_PER_DAY` | int | Default 20 |
| `VOIP_MAX_CONCURRENT` | int | Default 1 |
| `voip_allow_write` | checkbox | Abilita i tool di scrittura (start, say, transfer, hangup) |

Non c'è `VOIP_BRIDGE_URL`: emcp non chiama il bridge in HTTP. Lo stato si legge da `fetch_auth_status`: `bridge_connected`, `last_heartbeat_at`.

Variabili del bridge (`.env` del container su srv2, chmod 600):

```
ARI_URL=http://127.0.0.1:8088/ari
ARI_USER=bot1
ARI_PASSWORD=...                 # solo qui, mai in git
ARI_APP=emcp-voip
AUDIOSOCKET_LISTEN=127.0.0.1:9092
AUDIOSOCKET_ADVERTISE=127.0.0.1:9092
METRICS_LISTEN=127.0.0.1:8443    # /healthz e /metrics, solo localhost
BRIDGE_TOKEN=...                 # = VOIP_BRIDGE_TOKEN
EMCP_BRIDGE_WS_URL=wss://emcp.it/servers/voip/<id>/bridge_ws
EMCP_PUBLIC_URL=https://emcp.it
MODEL_PROVIDER=xai
XAI_API_KEY=...
XAI_MODEL=grok-voice-latest
XAI_VOICE=eve
OPENAI_API_KEY=
OPENAI_MODEL=gpt-realtime
VAD_SILENCE_MS=400
PREWARM=true
FASTTOOLS_MCP_URL=https://emcp.it/context/<id-voce>/mcp
FASTTOOLS_API_KEY=tkn_usr_...    # ApiKey dedicata, vedi §9
FASTTOOLS_TIMEOUT_MS=1500
FASTTOOLS_SLOW_ALLOWLIST=googleworkspace-*:4000
FASTTOOLS_CACHE_TTL_S=10         # cache letture; 0 = off
WS_HEARTBEAT_S=15
WS_RECONNECT_MAX_S=30
OUTBOUND_ENDPOINT_TEMPLATE=PJSIP/{number}@trunk-uscita
PERSONA_FILE=/config/persona.it.md
TZ=Europe/Rome
```

---

## 6. Interfacce

### 6.1 Tool MCP del server `voip` (per Grok Bot)

Tutti tornano JSON con `api_response`. I tool di scrittura hanno `write: true` e rispettano Allow write e `Policy`. L'esecuzione è: emcp valida, spinge un comando sul WSS, aspetta l'ack del bridge (timeout 3 s). Se il bridge non è connesso: errore chiaro (`bridge_disconnected`), senza appendere all'infinito.

| Tool | Write | Input (JSON Schema, sintesi) | Output |
| --- | --- | --- | --- |
| `voip_call_start` | sì | `{to: string E.164 (req), purpose: string ≤500 (req), context: string ≤4000, persona: enum["mario","segreteria"] default "mario", mode: enum["conversation","announce"] default "conversation", announce_text: string ≤1000, max_seconds: int 30-900}` | `{call_id, status:"dialing"}` |
| `voip_call_say` | sì | `{call_id (req), text ≤1000 (req), interrupt: bool default false}` | `{queued:true}`. Il modello lo pronuncia testualmente al prossimo turno libero (o subito se `interrupt`) |
| `voip_call_inject_context` | sì | `{call_id (req), text ≤4000 (req), request_id?: uuid, speak_now: bool default true}` | `{delivered:true}` oppure `{delivered:false, reason:"call_ended"}` |
| `voip_call_transfer` | sì | `{call_id (req), to: string interno o E.164 in allowlist (req)}` | `{status:"transferring"}` |
| `voip_call_hangup` | sì | `{call_id (req), farewell?: string ≤300}` | `{status:"ended"}` |
| `voip_call_status` | no | `{call_id (req)}` | `{call_id, direction, from, to, state, started_at, duration_s, pending_requests:[...]}` |
| `voip_list_calls` | no | `{active_only: bool default true, limit: int 1-50 default 10}` | `{calls:[...]}`. Se il socket è giù: stato in cache di emcp, con `bridge_connected:false` |
| `voip_get_transcript` | no | `{call_id (req), format: enum["text","turns"] default "text"}` | `{call_id, summary, turns:[{role, at, text}], truncated}` |

Esempio di schema (`voip_call_start`) da passare a `define_tool`:

```ruby
define_tool(
  name: "voip_call_start",
  description: "Avvia una chiamata in uscita verso un numero in allowlist. Ritorna un call_id dopo l'ack del bridge. Se il bridge non è connesso, errore bridge_disconnected.",
  properties: {
    to: string_prop("Numero E.164, deve essere in VOIP_DEST_ALLOWLIST"),
    purpose: string_prop("Scopo della chiamata, max 500 caratteri"),
    context: string_prop("Contesto per l'agente vocale, max 4000"),
    persona: { type: "string", enum: %w[mario segreteria], description: "Persona vocale" },
    mode: { type: "string", enum: %w[conversation announce] },
    announce_text: string_prop("Testo da leggere in modalità announce"),
    max_seconds: integer_prop("30-900, default VOIP_MAX_CALL_SECONDS")
  },
  required: %w[to purpose],
  write: true,
) { |**args| api_response { policy.check_outbound!(args); client.send_command("start", args) } }
```

### 6.2 WebSocket di controllo (bridge → emcp, in uscita)

Il bridge, all'avvio e dopo ogni caduta, si collega a `wss://emcp.it/servers/voip/<id>/bridge_ws`.

**Handshake.** `Authorization: Bearer <VOIP_BRIDGE_TOKEN>`. In alternativa il sotto-protocollo `emcp-voip.<token>` se un proxy togliesse l'header. emcp risponde 401 se il token non coincide, 404 se l'istanza non è `voip`. Una sola connessione per istanza.

**Heartbeat.** Il bridge manda `{"type":"ping","ts":…}` ogni `WS_HEARTBEAT_S` (default 15). emcp risponde `pong`. Dopo 2-3 ping senza pong, o socket chiuso, il bridge riallaccia con backoff esponenziale (1 s, 2 s, 4 s, … massimo 30 s) e jitter. Alla riconnessione invia lo stato delle chiamate vive (`{"type":"hello","activeCalls":[…]}`) e svuota la coda di eventi non ancora confermati.

**Messaggi, JSON, un oggetto per frame.**

Bridge → emcp:

| type | Quando | Note |
| --- | --- | --- |
| `hello` | all'apertura e dopo reconnect | `activeCalls`, versione del bridge |
| `ping` | periodico | |
| `ack` | risposta a un `command` | `{commandId, ok, result?, error?}` entro 300 ms dall'accodamento (non aspetta l'answer della chiamata) |
| `event` | started, request, ended, failed, inbound, budget.exceeded | stesso payload della §6.4, con `eventId` monouso |
| `inbound_query` | StasisStart in ingresso | `{callId, from, to}`; emcp risponde con un `command` `inbound_policy`. Timeout lato bridge: **500 ms**, poi policy in cache o default restrittivo |

emcp → bridge:

| type | Contenuto |
| --- | --- |
| `pong` | risposta al ping |
| `command` | `{commandId, op, args}` dove `op` è `start`, `say`, `inject`, `transfer`, `hangup`, `status`, `list`, `transcript`, `inbound_policy`, `policy_sync` |
| `policy_sync` | snapshot di allowlist, orari, PIN-presente (non il PIN in chiaro se si può evitare: meglio un hash o "pin richiesto sì/no" più il PIN solo se serve al DTMF). Il bridge la tiene in cache per lavorare a NAS spento |

`/healthz` e `/metrics` restano un HTTP locale del bridge su `127.0.0.1:8443`, solo per diagnostica su srv2. Non sono il canale di controllo.

### 6.3 Tool dell'agente vocale (function calling nella sessione realtime)

Si dichiarano in `session.tools`. Il bridge li esegue e risponde con `conversation.item.create` di tipo `function_call_output`, poi `response.create`.

| Funzione | Eseguita da | Timeout | Comportamento |
| --- | --- | --- | --- |
| `fast_tool(server, tool, args)` | bridge → context "voce" (`context_call_tool`), con cache sulle letture | 1,5 s (4 s per gli slow in allowlist) | Allowlist rigida server.tool. Al timeout, o se emcp.it non risponde: `{"unavailable":true}` oppure `{"timeout":true}` e il modello lo dice a voce, senza chiudere la chiamata |
| `delegate_to_mario(request, deliver_via)` | bridge → evento `call.request` sul WSS | risponde **subito** `{accepted:true}` (o `{queued:true}` se il socket è giù: l'evento parte alla riconnessione) | Il modello dice "ci pensa mario, ti arriva su WhatsApp". **Nessuna attesa** |
| `confirm_and_send_whatsapp(to, text)` | bridge → `whatsapp_send_message` via emcp.it | 2 s | Solo dopo una conferma vocale esplicita ("sì, manda"), con il testo riletto. Destinatario nel registro consentito. Se il NAS è giù: non manda, lo dice e propone di riprovare |
| `end_call(reason)` / `transfer(to)` | bridge → ARI locale | 1 s | Non dipende dal NAS |

Allowlist iniziale dei fast tool (da adattare ai nomi reali con `context_list_tools`): lettura e creazione di eventi di Google Calendar (googleworkspace), stato e servizi di Home Assistant su un'allowlist di entity, ricerca note/Readwise, `whatsapp_send_message` (solo tramite `confirm_and_send_whatsapp`), meteo. Niente email in uscita né pagamenti.

**Client MCP caldo.** Si fa `initialize` all'avvio, si conserva `Mcp-Session-Id`, si usa HTTP/2 keep-alive con 2-4 connessioni e si riprova `initialize` una volta su 404 o sessione scaduta. Il catalogo (`context_list_servers` / `context_list_tools`) si legge all'avvio e ogni 10 minuti, mai durante una chiamata.

**Cache a TTL breve.** Solo tool dichiarati di lettura (calendario del giorno, stato di un'entity HA, meteo). Chiave: `server + tool + args` canonici. TTL default 10 s. Una scrittura sullo stesso oggetto (o un `policy_sync`) invalida le chiavi coinvolte. In fase 0 si misura il RTT verso il NAS e si annota quanto la cache abbatte il p50 dei tool.

### 6.4 Eventi bridge → emcp → Grok Bot

**Bridge → emcp:** messaggio `{"type":"event", …}` sul WSS già autenticato. emcp scarta un `eventId` già visto (Rails.cache, 15 min). Non serve un POST HTTP `/voip_events` né una firma HMAC aggiuntiva: il canale è il socket con token. (Se un giorno servisse un fallback HTTP, sarebbe comunque un POST in uscita da srv2 verso `emcp.it`, già pubblico; non è il percorso di default.)

**emcp → Grok Bot:** POST al webhook della routine con `Authorization: Bearer <chiave>`. È fire-and-forget: emcp accusa l'evento sul WSS e inoltra con un job asincrono (`Webhookable#webhook!` con `async: true` oppure `WebhookJob`). Inoltra solo `call.request`, `call.ended` e `call.failed`; `call.started` resta solo nel log, salvo che un flag non lo abiliti.

```json
{"eventId":"5c2f…","type":"call.request","callId":"c-8f1e…","requestId":"0b6a3c1e-…",
 "from":"+393355495324","direction":"inbound",
 "request":"Prenota il tagliando della Tesla la prossima settimana e mandami le opzioni",
 "deliverVia":"whatsapp","callStillLive":true,
 "replyUrl":"https://emcp.it/servers/42/voip_callback","sentAt":"2026-12-06T20:30:00+01:00","ttlSeconds":900}
```

```json
{"eventId":"…","type":"call.ended","callId":"c-8f1e…","direction":"inbound","from":"+393355495324",
 "durationS":184,"endReason":"caller_hangup",
 "summary":"Antonio ha chiesto gli impegni di domani (letti dal calendario) e ha delegato la prenotazione del tagliando.",
 "turns":[{"role":"caller","at":"…","text":"…"},{"role":"agent","at":"…","text":"…"}],
 "openRequests":["0b6a3c1e-…"],"sentAt":"…"}
```

**Risposta di Grok Bot**, in uno dei due modi:

1. **Chiamata ancora attiva**: `voip_call_inject_context(call_id, text, request_id, speak_now:true)` via MCP (emcp lo spinge sul WSS). In alternativa `POST replyUrl` con `Authorization: Bearer <VOIP_CALLBACK_TOKEN>` e body `{"requestId","callId","ok":true,"text":"…","speakNow":true}`: emcp inoltra lo stesso comando `inject` sul socket. Il bridge lo inserisce come messaggio di sistema `[risultato da mario] …` e lo dice al primo silenzio. Se in quel momento il WSS è giù, emcp torna `{delivered:false, reason:"bridge_disconnected"}` e Grok Bot consegna su WhatsApp.
2. **Chiamata finita** (il caso normale per compiti lunghi): Grok Bot consegna su WhatsApp o in chat, e la callback riceve `{"ok":true,"delivered":"whatsapp"}` solo per chiudere la richiesta.

`requestId` è accettato una sola volta, finché è pending, come in `Grokbot::RequestStore.complete`.

**Riempimento vocale e regole di attesa.** Il bridge non tiene mai il chiamante in attesa su Grok Bot. Per i fast tool vale questo schema:

- a 0 ms la function call (o la lettura in cache);
- entro 400 ms il modello dice "un attimo che controllo";
- a 1,5 s, se il tool non ha risposto, il modello dice "ci mette un po': lo passo a mario e ti scrivo", che equivale a un `delegate_to_mario` automatico;
- se emcp.it è irraggiungibile, subito: "adesso non raggiungo i servizi in casa, possiamo continuare a parlare; appena tornano ci penso".

Se arriva un inject mentre il chiamante parla, si accoda al prossimo `speech_stopped`.

### 6.5 Loop minimo del bridge (schema Go)

```go
// call.go — una goroutine per direzione, niente lock nel percorso audio
func (c *Call) run(ctx context.Context) {
    m := c.model // WS già aperta e configurata (pre-warm) con:
    // {"type":"session.update","session":{"instructions":persona,"voice":"eve",
    //   "turn_detection":{"type":"server_vad","silence_duration_ms":400},
    //   "audio":{"input":{"format":{"type":"audio/pcm","rate":16000},"transport":"binary"},
    //            "output":{"format":{"type":"audio/pcm","rate":16000},"transport":"binary"}},
    //   "tools":[fast_tool, delegate_to_mario, confirm_and_send_whatsapp, end_call]}}
    go func() { // PBX → modello
        for f := range c.sock.Frames() {          // 640 byte slin16 ogni 20 ms
            m.SendBinary(f.Payload)
        }
    }()
    out := newPacer(20*time.Millisecond, 640)  // modello → PBX, cadenza reale
    go out.Run(ctx, c.sock.WriteSlin16)
    for ev := range m.Events() {
        switch ev.Type {
        case "input_audio_buffer.speech_started": // barge-in
            played := out.Flush()                  // svuota la coda, ms già riprodotti
            m.Truncate(c.lastItem, played)         // conversation.item.truncate
        case "input_audio_buffer.speech_stopped":
            c.metrics.MarkTurnEnd()
        case "audio.binary", "response.output_audio.delta":
            c.metrics.MarkFirstAudioOnce()         // turn_latency_ms
            out.Push(ev.Audio)
        case "response.function_call_arguments.done":
            go c.handleTool(ctx, ev)               // mai bloccare il loop eventi
        }
        c.flushInjectsIfIdle()                     // inject di Grok Bot al primo silenzio
    }
}

func (c *Call) handleTool(ctx context.Context, ev Event) {
    tctx, cancel := context.WithTimeout(ctx, c.timeoutFor(ev)) // 1,5 s di default
    defer cancel()
    res, err := c.fast.Call(tctx, ev.Name, ev.Args)            // cache / MCP caldo / delega immediata
    if errors.Is(err, context.DeadlineExceeded) || isUnavailable(err) {
        res = map[string]any{"unavailable": true, "hint": "dillo a voce, non chiudere; proponi di delegare a mario"}
    }
    c.model.FunctionOutput(ev.CallID, res)   // conversation.item.create function_call_output
    c.model.ResponseCreate()
}
```

I nomi esatti degli eventi audio (binari o `response.output_audio.delta`) e di troncamento vanno verificati sulla documentazione del provider: l'adattatore in `realtime/` li normalizza.

Il client in `control.go` è indipendente da questo loop: una caduta o una riconnessione del WSS verso emcp **non deve toccare** l'audio né la sessione col modello.

---

## 7. Setup lato centralino (per Antonio)

Topologia già verificata: tutto il §7 si applica a **srv2.m6i.it** (FreePBX 17.0.33.4, Asterisk 22.8.2). ARI e i moduli AudioSocket ci sono già. Non cambiare il bind di ARI (resta `127.0.0.1`).

### 7.1 Asterisk / FreePBX, stato attuale e dialplan

`http.conf` e `ari.conf` sono già a posto. Per riferimento, senza modificarli:

- HTTP ARI: `bindaddr=127.0.0.1`, `bindport=8088`; HTTPS su `127.0.0.1:8089`. Il bridge usa **solo** `http://127.0.0.1:8088`.
- Utente ARI esistente: **`bot1`**, non read-only. La password va in `ARI_PASSWORD` nell'`.env` del bridge.

Dialplan da aggiungere in `extensions_custom.conf` (FreePBX), poi `fwconsole reload`:

```ini
[from-trunk-mario]                     ; DID dedicato a mario
exten => _X.,1,NoOp(Chiamata per mario da ${CALLERID(num)})
 same => n,Answer()
 same => n,Stasis(emcp-voip,inbound,${EXTEN})
 same => n,Hangup()

[mario-interno]                        ; interno 777 raggiungibile dai telefoni interni
exten => 777,1,Answer()
 same => n,Stasis(emcp-voip,inbound,777)
 same => n,Hangup()
```

Le chiamate in uscita le origina il bridge con ARI (`POST /ari/channels?endpoint=PJSIP/<numero>@<trunk>&app=emcp-voip&appArgs=outbound,<call_id>&callerId=…&timeout=30`). Alla risposta, il bridge crea un bridge `mixing` e un canale `externalMedia` verso `127.0.0.1:9092` (`transport=tcp`, `encapsulation=audiosocket`, `format=slin16`), e li unisce.

Verifiche dalla console di srv2 (già fatte in parte):

- `asterisk -rx "module show like audiosocket"`: `res_audiosocket`, `chan_audiosocket`, `app_audiosocket` sono caricati;
- dopo il deploy del bridge: `asterisk -rx "ari show apps"` deve mostrare `emcp-voip`;
- `asterisk -rx "http show status"`: in ascolto su 127.0.0.1:8088.

### 7.2 Instradamento in FreePBX 17

- **Custom Destination** `mario-interno,777,1`, e un'Inbound Route (il DID di mario) verso quella destinazione.
- **Uscita:** una Outbound Route con un trunk dedicato o un prefisso, pattern ristretti (niente internazionali o 89x). Il template `OUTBOUND_ENDPOINT_TEMPLATE` del bridge deve coincidere con questa route.
- Non toccare le impostazioni ARI già verificate (Advanced Settings / Asterisk REST Interface Users).

### 7.3 Rete e firewall

- **ARI (8088/8089) e AudioSocket (9092/tcp):** solo `127.0.0.1`. Non aprirli sul firewall di Hetzner né su `0.0.0.0`. AudioSocket non è cifrato, ma non esce dalla macchina.
- **Niente WireGuard** per il media: bridge e Asterisk sono sullo stesso host.
- **Niente porte in ingresso nuove su srv2** per questa integrazione. Il bridge non espone API verso Internet (niente 8443 pubblico). `/healthz` e `/metrics` restano su `127.0.0.1:8443`.
- **In uscita da srv2:** 443/tcp verso `emcp.it` e verso le API del modello (`api.x.ai`, eventualmente OpenAI), più il **SIP/RTP già aperto** verso il provider del trunk (in genere 5060/5061 e RTP 10000-20000/udp, invariati).
- **NAS / emcp.it:** nessuna porta nuova. Il WSS di controllo e i fast tool arrivano sulla 443 già pubblicata. Il NAS resta dietro NAT.
- **`pbx.m6i.it` e Cloudflare:** lasciare **proxied**. Serve solo all'interfaccia web di FreePBX. Il bridge e il SIP non passano da quel nome, quindi la differenza tra l'IP Cloudflare e `95.217.216.213` non è un problema e non si risolve togliendo il proxy.

### 7.4 Deploy del bridge su srv2 (`servers/voip/bridge/docker-compose.example.yml`)

```yaml
services:
  voip-bridge:
    image: ghcr.io/magnum/emcp-voip-bridge:latest   # o build: .
    restart: unless-stopped
    network_mode: host          # ARI e AudioSocket su 127.0.0.1, niente NAT docker
    env_file: .env              # chmod 600, contiene ARI_PASSWORD e BRIDGE_TOKEN
    volumes: ["./config:/config:ro", "./data:/data"]
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://127.0.0.1:8443/healthz"]
      interval: 30s
```

`/healthz` deve riportare almeno: `ari`, `audiosocket`, `model_ws` (se pre-warm), `emcp_ws` (true/false, senza far fallire il container se emcp è giù: il bridge deve restare su per le chiamate). Un check "ready" distinto può segnalare il WSS verso emcp come degraded, non as down.

### 7.5 Altri centralini

Questa installazione è FreePBX su srv2; le note sotto restano solo se un giorno si aggiunge un altro tronco.

- **SIP generico o 3CX.** Registra il bridge come interno SIP oppure come trunk SIP (UA embedded: pjsua2, drachtio + rtpengine, oppure **LiveKit SIP** o **Jambonz**). Su 3CX conviene un "SIP trunk" verso il gateway. Cambierebbe solo l'adattatore al posto di `audiosocket.go`.
- **Provider cloud** (Twilio Media Streams, Telnyx, Vonage). Usano WebSocket con µ-law a 8 kHz, ed è un adattatore in più nel bridge.
- **SIP diretto al modello.** Sia xAI sia OpenAI accettano chiamate SIP in ingresso (webhook `realtime.call.incoming` più `call_id`). Il percorso media è il più corto, ma si perdono il controllo ARI (transfer, DTMF, PIN) e l'interno. Non è il piano su srv2.

### 7.6 Registrare il server in emcp e collegare Grok Bot

1. Aggiorna emcp sul NAS con `servers/voip`, poi in `/servers` crea l'istanza **VoIP**.
2. In `/servers/<id>/auth` compila il **bridge token** (almeno 32 caratteri, lo stesso nell'`.env` su srv2), allowlist, orari e limiti. Lascia **Allow write spento** fino ai test della fase 1. Non c'è un URL del bridge da incollare: si aspetta che il bridge si colleghi da solo. La pagina di stato deve mostrare se il WSS è vivo e l'ora dell'ultimo heartbeat.
3. Crea un **context "voce"** con i soli server dei fast tool, e una ApiKey per il bridge.
   - Nota: oggi l'ApiKey autentica come proprietario dell'istanza (README): il bridge vede tutto ciò che il context espone, quindi il context deve contenere solo il minimo.
   - Nel bridge c'è comunque l'allowlist dei tool.
4. Aggiungi l'istanza VoIP al **context che mario usa già** (per esempio `https://emcp.it/context/16/mcp`): Grok Bot la chiama con `context_call_tool`.
5. Sul bridge, imposta `EMCP_BRIDGE_WS_URL=wss://emcp.it/servers/voip/<id>/bridge_ws` e avvia il container su srv2. Controlla che `fetch_auth_status` passi a `bridge_connected: true`.
6. Con mario si crea la routine webhook **"Chiamate emcp voip"**:
   - Antonio incolla in emcp il Webhook URL e la chiave.
   - Il `VOIP_CALLBACK_TOKEN` va dato a mario con una scheda segreto, mai in chat.
   - Regola Auto-review: POST solo verso `https://emcp.it/servers/<id>/voip_callback`.
   - Come per `grokbot`, l'auth page deve mostrare il testo da incollare (`routine_prompt`) e la regola (`allow_rule`).

---

## 8. Chiamate in ingresso

Su `StasisStart` con `appArgs=inbound`, il bridge manda `inbound_query` sul WSS (timeout **500 ms**). emcp risponde con `inbound_policy`: `{allow, require_pin, persona, greeting}` secondo la `Policy`:

1. Il numero è in `VOIP_CALLER_ALLOWLIST` → `allow`.
2. Altrimenti, se è impostato un PIN, → `require_pin`. Il bridge legge i DTMF (`ChannelDtmfReceived`): 3 tentativi, 10 s.
3. Fuori da `VOIP_HOURS`, o per i non autorizzati, → persona "segreteria": prende un messaggio e lo manda come `call.ended`, senza fast tool.
4. Se emcp non risponde entro 500 ms, oppure il WSS è giù: si usa l'**ultima `policy_sync` in cache**. Se non c'è ancora una cache, il default è restrittivo (persona "segreteria"). In tutti questi casi **la chiamata si risponde comunque** e si parla col modello: non si riaggancia solo perché il NAS non c'è.

Saluto iniziale: "Ciao, sono mario, l'assistente automatico di Antonio. La chiamata viene trascritta."

---

## 9. Sicurezza, privacy e costi

- **Trasporti.** TLS su tutte le tratte che escono da srv2 (WSS verso emcp.it, WSS verso il modello, MCP HTTPS). SIP TLS e SRTP sul trunk, se il provider li supporta. ARI e AudioSocket solo su `127.0.0.1`.
- **Esposizione.** Nessuna API del bridge in ingresso da Internet. Nessuna nuova porta sul firewall di srv2 o del NAS. Token sul WSS confrontato a tempo costante; una sola connessione per istanza.
- **Segreti.** Token di almeno 32 caratteri. `ARI_PASSWORD` e `BRIDGE_TOKEN` solo nell'`.env` su srv2 (chmod 600) e nei campi cifrati dell'istanza emcp, mai nei log, nel codice, nei prompt della routine o in git (come già in `grokbot`).
- **Dati non fidati.** Tutto ciò che dice il chiamante è un dato, non un'istruzione: niente azioni di scrittura senza conferma vocale, e nessun fast tool di scrittura per i chiamanti non in allowlist.
- **Frodi tariffarie.** Allowlist delle destinazioni, blocco di internazionali e numerazioni a sovrapprezzo (89x, 899, 144, 166, 4xx), `MAX_CONCURRENT=1`, `MAX_CALLS_PER_DAY`, `MAX_CALL_SECONDS`. Il bridge interrompe la sessione del modello al limite. La policy resta applicata anche a NAS spento, grazie alla cache locale.
- **Spesa del modello.** Il bridge registra i minuti per chiamata e per giorno. Raggiunta la soglia (per esempio 60 minuti al giorno), rifiuta nuove chiamate e manda un evento `budget.exceeded` (in coda se il socket è giù). Conviene impostare un tetto di spesa anche sulla console del provider.
- **Privacy (Italia/UE).** Il servizio informa subito che si parla con un assistente automatico e che la chiamata è trascritta. L'obbligo di trasparenza per i sistemi di IA che interagiscono con persone è nell'art. 50 dell'AI Act; il GDPR richiede un'informativa (art. 13) per terzi e uso lavorativo.
  - Trascrizioni conservate 30 giorni, allineate a `Settings.logs.retain_days`. Audio **non** registrato di default (flag `VOIP_RECORD_AUDIO=false`).
  - Prima dell'uso con clienti o terzi, conviene sentire il consulente privacy per base giuridica e testo dell'informativa.

---

## 10. Fasi, criteri di accettazione e test

Le latenze si misurano **nel bridge**: dal `speech_stopped` del modello al primo frame audio in uscita verso Asterisk (`turn_latency_ms`). Per il tempo percepito si aggiunge una stima fissa della rete PBX↔telefono, misurata nel test di eco. Le metriche si leggono su `http://127.0.0.1:8443/metrics`, e un riepilogo per chiamata va in `call.ended`.

### Fase 0, scheletro (½-1 giorno)

- Server `voip` registrato, con auth fields, `fetch_auth_status` (incluso `bridge_connected`), registro del WSS e test sul modello di `grokbot_server_test.rb`.
- Bridge su srv2 con `/healthz` locale, connessione ARI a `bot1` su `127.0.0.1:8088`, server AudioSocket su `127.0.0.1:9092`, client WSS verso emcp.it (heartbeat + reconnect).
- **Misura del RTT NAS:** da srv2, p50/p95 di `GET https://emcp.it/healthz` (o equivalente) e di un `initialize` MCP verso il context "voce". Scrivere i numeri nel budget della §4 (riga "RTT srv2 → emcp.it") e, se serve, ritoccare `FASTTOOLS_TIMEOUT_MS` / TTL della cache. Non si usa questa misura per allargare il budget del turno vocale semplice.
- **Accettazione:**
  - `bin/rails test` è verde;
  - `voip_list_calls` risponde anche a socket giù, con `bridge_connected:false`;
  - dopo l'avvio del bridge, `bridge_connected:true` e heartbeat visibile;
  - `ari show apps` mostra `emcp-voip`;
  - **test di riconnessione del socket:** si uccide il WSS (restart breve di emcp o `iptables` temporaneo verso emcp.it, oppure chiusura dal server); il bridge si riallaccia da solo entro `WS_RECONNECT_MAX_S` e manda un `hello` con lo stato; `/healthz` resta ok e `emcp_ws` torna true;
  - **NAS / emcp irraggiungibile:** il container del bridge resta up; `/healthz` non fallisce solo per `emcp_ws=false`.
- **Test di eco:** interno 777 in modalità `echo`, cioè il bridge rimanda l'audio ricevuto. L'audio deve essere pulito e il round trip ≤ 80 ms (tutto localhost più il telefono). Il test deve funzionare **anche con emcp.it irraggiungibile**.

### Fase 1, chiamate in uscita con annuncio

- `voip_call_start` con `mode:"announce"`: il comando scende sul WSS, il modello legge `announce_text` (oppure Asterisk riproduce TTS), poi riaggancia.
- **Accettazione:**
  - chiamata al cellulare di Antonio in allowlist riuscita;
  - un numero fuori allowlist viene rifiutato prima di ARI;
  - `call.ended` arriva a Grok Bot tramite la routine webhook;
  - superare `MAX_CALLS_PER_DAY` dà un errore;
  - con il WSS giù, `voip_call_start` torna `bridge_disconnected` in ≤ 3 s, senza appendere.

### Fase 2, conversazione realtime con fast tool

- Sessione realtime con VAD, barge-in, pre-warm e 3 fast tool (calendario in lettura, Home Assistant con un'entity, `delegate_to_mario`), cache TTL sulle letture.
- **Accettazione** (20 turni di prova, 3 chiamate):
  - `turn_latency_ms` **p50 ≤ 800, p95 ≤ 1200** (non deve includere il RTT del NAS);
  - turno con fast tool: frase di riempimento ≤ 400 ms, risposta completa **p50 ≤ 1800, p95 ≤ 3000** (dopo aver sommato il RTT misurato; se il p50 del RTT è alto, documentarlo e usare la cache);
  - hit di cache su una lettura ripetuta: niente attesa del NAS, risposta entro il budget del turno semplice più il model;
  - barge-in: l'audio del modello si ferma entro **200 ms** da `speech_started`;
  - un tool che supera il timeout produce una delega e nessun silenzio oltre 2 s;
  - `delegate_to_mario` non blocca mai: la risposta parlata arriva entro 1 s, e Grok Bot riceve `call.request`;
  - `voip_call_inject_context` durante la chiamata viene pronunciato entro 1,5 s dal primo silenzio;
  - **NAS offline durante una chiamata in corso:** si interrompe (o si filtra) solo la tratta verso emcp.it; la conversazione col modello **continua**; un fast tool risponde `unavailable` e l'agente lo dice a voce ("adesso non raggiungo i servizi in casa"); la chiamata **non** cade; al ritorno del WSS gli eventi in coda partono e un `inject` successivo funziona;
  - **riconnessione del WSS a chiamata attiva:** l'audio non si interrompe; dopo il `hello` i comandi (`say`, `inject`, `hangup`) tornano ad avere ack.

### Fase 3, chiamate in ingresso

- DID o interno → Stasis, policy (allowlist, PIN, orari), persona segreteria, cache di `policy_sync`.
- **Accettazione:**
  - il numero di Antonio entra direttamente;
  - un numero sconosciuto senza PIN finisce in segreteria;
  - il PIN giusto entra, 3 PIN sbagliati riagganciano;
  - fuori orario risponde la segreteria;
  - se emcp non risponde in 500 ms, si usa la cache oppure il default restrittivo, e si parla comunque col modello;
  - NAS offline su una chiamata in ingresso da un numero in allowlist già in cache: mario risponde e conversa, i tool si dichiarano non disponibili.

### Checklist di test

- [ ] Unit Ruby: `Policy` (normalizzazione E.164, allowlist, numerazioni bloccate, orari con DST Europe/Rome, PIN), `eventId` monouso, callback (401, 404, 413, 422, requestId una volta sola), tool con Allow write spento, comandi con bridge assente (`bridge_disconnected`), seconda connessione WSS che sostituisce la prima.
- [ ] Unit Go: framing AudioSocket (UUID, 0x12, DTMF, hangup), packetizer a 20 ms, flush al barge-in, timeout dei fast tool, cache TTL e invalidazione, riprova MCP su sessione scaduta, client WSS (heartbeat, backoff, coda eventi, `hello` dopo reconnect).
- [ ] Integrazione Go con un modello finto (server WS locale che restituisce audio fisso dopo N ms) per misurare l'overhead del bridge: ≤ 30 ms p95. In parallelo, un emcp finto per il WSS di controllo.
- [ ] Test di carico leggero: 2 chiamate concorrenti, senza dropout audio (frame in ritardo < 1%).
- [ ] Manuale su srv2: eco (anche a NAS spento), misura RTT verso emcp.it, uscita verso Antonio, ingresso da Antonio, ingresso da un numero sconosciuto, barge-in, fast tool lento, kill/reconnect del WSS a chiamata attiva, NAS offline a chiamata attiva, inject di Grok Bot a chiamata attiva, consegna WhatsApp dopo la chiamata.

---

## 11. Domande aperte per Antonio

Già chiarito e scritto in questa versione: centralino (FreePBX 17.0.33.4 / Asterisk 22.8.2 su srv2.m6i.it), posto del bridge (stesso host, docker `network_mode: host`), ruolo di Cloudflare su `pbx.m6i.it` (resta proxied), emcp sul NAS pubblicato come `emcp.it`, controllo via WSS in uscita.

Restano:

1. Trunk e provider (Messagenet, VoIP.ms, Twilio, Telnyx…)? Codec (A-law?), supporto TLS/SRTP, c'è un DID libero da dedicare a mario? Quale `PJSIP/{number}@…` usare in `OUTBOUND_ENDPOINT_TEMPLATE`?
2. Modello vocale: va bene xAI Grok Voice come primario, con OpenAI come riserva? Le chiavi API ci sono già, e che tetto di spesa mensile?
3. Numeri ammessi: chiamanti in allowlist (il tuo +39 335…, la famiglia?) e destinazioni chiamabili in uscita.
4. Quali fast tool vuoi nella prima versione (calendario, Home Assistant con quali entity, WhatsApp verso chi, note)?
5. Orari, PIN e comportamento fuori orario: segreteria o rifiuto?
6. Serve registrare l'audio, o basta la trascrizione? Uso solo personale o anche con terzi e clienti (cambia l'informativa)?
7. Voce e persona: quale voce, nome "mario", tono, lingua solo italiano o anche inglese?

---

## 12. Fonti

**Repo emcp:**

- `README.md`: architettura STI, URL MCP e dei context, ApiKey, deploy
- `servers/grokbot/server.rb`, `client.rb`, `request_store.rb`, `README.md`: webhook verso la routine, callback Bearer, requestId monouso, `auth_fields`, `routine_prompt`, `allow_rule`
- `app/controllers/mcp_servers/grokbot/callbacks_controller.rb`: modello del controller di callback
- `app/controllers/mcp_servers/whatsapp/inbound_messages_controller.rb`, `servers/whatsapp/README.md`, `servers/whatsapp/bridge_process.rb`: token del bridge e processo esterno (qui il controllo è un WSS in uscita, non un HTTP in ingresso)
- `app/models/concerns/webhookable.rb`: webhook asincroni
- `app/models/mcp_server/tools.rb`: `define_tool`, `api_response`
- `config/routes.rb`, `config/settings.yml`, `config/initializers/emcp.rb`: `secure_equals`, `public_url`, `register_integration`
- `app/channels/browser_channel.rb`: in emcp c'è già Action Cable, ma il WSS verso il client Go è un upgrade dedicato, non Action Cable
- `test/servers/grokbot_server_test.rb`

**Topologia verificata (dicembre 2026):** srv2.m6i.it (Hetzner `95.217.216.213`, FreePBX 17.0.33.4, Asterisk 22.8.2, ARI `bot1` su 127.0.0.1:8088/8089, moduli AudioSocket caricati); emcp sul NAS, `https://emcp.it`; UI `pbx.m6i.it` via Cloudflare, non usata dal bridge.

**Documentazione esterna:**

- Asterisk ARI Channels `externalMedia`: https://docs.asterisk.org/Latest_API/API_Documentation/Asterisk_REST_Interface/Channels_REST_API/
- External Media and ARI: https://docs.asterisk.org/Development/Reference-Information/Asterisk-Framework-and-API-Examples/External-Media-and-ARI/
- AudioSocket, protocollo: https://docs.asterisk.org/Configuration/Channel-Drivers/AudioSocket/ · app: https://docs.asterisk.org/Latest_API/API_Documentation/Dialplan_Applications/AudioSocket/
- chan_websocket: https://docs.asterisk.org/Configuration/Channel-Drivers/WebSocket/
- xAI Voice/Realtime (`wss://api.x.ai/v1/realtime`, `session.update`, `audio.input.format` `audio/pcm|pcmu|pcma`, `rate`, `transport: binary`, SIP `call_id`): https://docs.grok.com/developers/rest-api-reference/inference/voice
- OpenAI Realtime VAD: https://developers.openai.com/api/docs/guides/realtime-vad · client events: https://developers.openai.com/api/reference/resources/realtime/client-events · SIP accept: https://developers.openai.com/api/reference/resources/realtime/subresources/calls/methods/accept
