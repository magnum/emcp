package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestPacerPrimesFlushesAndStaysUnderThirtyMilliseconds(t *testing.T) {
	pacer := &Pacer{}
	if _, ok := pacer.Take(); ok {
		t.Fatal("a single frame must wait for the jitter buffer")
	}
	pacer.Push(bytes.Repeat([]byte{1}, slin16Bytes))
	if _, ok := pacer.Take(); ok {
		t.Fatal("one frame is not enough to prime")
	}
	pacer.Push(bytes.Repeat([]byte{1}, slin16Bytes*2))
	if _, ok := pacer.Take(); !ok {
		t.Fatal("expected a frame after two are buffered")
	}
	started := time.Now()
	played := pacer.Flush()
	if time.Since(started) > 200*time.Millisecond {
		t.Fatal("flush took too long")
	}
	if played != 20 {
		t.Fatalf("played %d", played)
	}
	if _, ok := pacer.Take(); ok {
		t.Fatal("flush must drop audio that was not written")
	}

	pacer.Push(bytes.Repeat([]byte{1}, slin16Bytes*2))
	samples := make([]float64, 0, 100)
	for i := 0; i < 100; i++ {
		start := time.Now()
		pacer.Push(bytes.Repeat([]byte{2}, slin16Bytes))
		if _, ok := pacer.Take(); !ok {
			t.Fatal("missing frame")
		}
		samples = append(samples, float64(time.Since(start).Microseconds())/1000)
	}
	sort.Float64s(samples)
	p95 := samples[94]
	if p95 > 30 {
		t.Fatalf("bridge overhead p95 %.2fms", p95)
	}
}

func TestConversationAttachesMixingBridgeAndGreets(t *testing.T) {
	var mu sync.Mutex
	var hits []string
	var bodies []string
	ari := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		mu.Lock()
		hits = append(hits, r.URL.RequestURI())
		bodies = append(bodies, string(raw))
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case strings.Contains(r.URL.Path, "externalMedia"):
			_, _ = io.WriteString(w, `{"id":"media-1"}`)
		case r.URL.Path == "/bridges":
			_, _ = io.WriteString(w, `{"id":"br-1"}`)
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer ari.Close()
	outbound := newTestOutbound(ari, `{"destAllowlist":["+390000000000"],"maxCallsPerDay":5,"maxConcurrent":1,"maxCallSeconds":60}`)
	outbound.ARI.Config.ARIApp = "emcp-voip"
	outbound.ARI.Config.AudioSocketAdvertise = "127.0.0.1:9092"
	voice := &scriptVoice{provider: "xai"}
	outbound.DialVoice = func(context.Context, Config, string) (Voice, error) { return voice, nil }
	result, err := outbound.Prepare(map[string]any{
		"to": "+390000000000", "mode": "conversation", "purpose": "fissare un appuntamento",
		"context": "domani pomeriggio", "persona": "segreteria",
	})
	if err != nil {
		t.Fatal(err)
	}
	id, _ := result["call_id"].(string)
	if !outbound.HandleStasis(context.Background(), stasisEvent{
		Args:    []string{"outbound", id},
		Channel: ariChan{ID: "ch-1"},
	}) {
		t.Fatal("stasis was not claimed")
	}
	mu.Lock()
	defer mu.Unlock()
	joined := strings.Join(hits, "\n") + "\n" + strings.Join(bodies, "\n")
	if !strings.Contains(joined, "externalMedia") || !strings.Contains(joined, "slin16") || !strings.Contains(joined, "127.0.0.1:9092") {
		t.Fatal(joined)
	}
	if !strings.Contains(joined, "/bridges?type=mixing") || !strings.Contains(joined, "addChannel") {
		t.Fatal(joined)
	}
	if !strings.Contains(joined, "audiosocket") {
		t.Fatal(joined)
	}
	talk := outbound.getTalk(id)
	if talk == nil || !strings.Contains(talk.instructions, openingLine) || !strings.Contains(talk.instructions, outsideRailsLine) || !strings.Contains(talk.instructions, "domani pomeriggio") {
		t.Fatal("prompt")
	}
	if !voice.saw(`"type":"response.create"`) {
		t.Fatal(voice.dump())
	}
}

func TestConversationPrewarmsWhileOriginating(t *testing.T) {
	release := make(chan struct{})
	var once sync.Once
	unblock := func() { once.Do(func() { close(release) }) }
	defer unblock()
	ari := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("endpoint") == "" {
			http.NotFound(w, r)
			return
		}
		<-release
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"id":"ch-1"}`)
	}))
	defer ari.Close()
	outbound := newTestOutbound(ari, `{"destAllowlist":["+390000000000"],"maxCallsPerDay":5,"maxConcurrent":1,"maxCallSeconds":60}`)
	outbound.Config.Prewarm = true
	outbound.Config.ARIApp = "emcp-voip"
	dialed := make(chan struct{})
	outbound.DialVoice = func(context.Context, Config, string) (Voice, error) {
		close(dialed)
		return &scriptVoice{provider: "xai"}, nil
	}
	result, err := outbound.Prepare(map[string]any{"to": "+390000000000", "mode": "conversation", "purpose": "avviso"})
	if err != nil {
		t.Fatal(err)
	}
	outbound.Begin(result["call_id"].(string))
	select {
	case <-dialed:
	case <-time.After(300 * time.Millisecond):
		t.Fatal("session was not opened while the call was ringing")
	}
	unblock()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, ok := outbound.Registry.Get(result["call_id"].(string)); ok {
			if call, found := outbound.Registry.Get(result["call_id"].(string)); found && call.ChannelID == "ch-1" {
				break
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	call, found := outbound.Registry.Get(result["call_id"].(string))
	if !found || call.ChannelID != "ch-1" {
		t.Fatal("originate did not bind the channel")
	}
	if outbound.metrics().ModelSessions.Load() < 1 {
		t.Fatal("prewarm did not mark the model session")
	}
	outbound.finishTalk(result["call_id"].(string), "remote_hangup")
	if outbound.metrics().ModelSessions.Load() != 0 {
		t.Fatal("model session leaked")
	}
}

func TestFastToolFillerTimeoutCacheAndDelegate(t *testing.T) {
	voice := &scriptVoice{provider: "xai"}
	var delegated atomicCount
	var runs atomicCount
	fast := &Fast{
		Timeout: 40 * time.Millisecond,
		TTL:     time.Second,
		Entity:  "light.studio",
		Run: func(ctx context.Context, server, tool string, _ map[string]any) (map[string]any, error) {
			runs.add()
			if tool == "list_events" {
				<-ctx.Done()
				return nil, ctx.Err()
			}
			return map[string]any{"state": "on"}, nil
		},
	}
	call := &talk{
		ctx:   context.Background(),
		voice: voice,
		fast:  fast,
		pacer: &Pacer{},
		delegateFn: func(string, string) bool {
			delegated.add()
			return false
		},
	}
	started := time.Now()
	call.onFunction("fast_tool", "fn-1", `{"server":"googleworkspace","tool":"list_events","args":{"day":"tomorrow"}}`)
	if !voice.sawWithin(fillerLine, 400*time.Millisecond) {
		t.Fatal(voice.dump())
	}
	if time.Since(started) > 400*time.Millisecond {
		t.Fatal("filler waited on the tool")
	}
	if !voice.sawWithin("timeout", 2*time.Second) || delegated.n() != 1 {
		t.Fatalf("delegate %d %s", delegated.n(), voice.dump())
	}

	call.onFunction("fast_tool", "fn-2", `{"server":"homeassistant","tool":"get_state","args":{"entity_id":"light.studio"}}`)
	if !voice.sawWithin("state", time.Second) {
		t.Fatal(voice.dump())
	}
	cached := runs.n()
	call.onFunction("fast_tool", "fn-3", `{"server":"homeassistant","tool":"get_state","args":{"entity_id":"light.studio"}}`)
	if !voice.sawWithin("state", time.Second) {
		t.Fatal(voice.dump())
	}
	if runs.n() != cached {
		t.Fatal("cache hit called the NAS")
	}
	call.onFunction("fast_tool", "fn-4", `{"server":"googleworkspace","tool":"create_event","args":{}}`)
	if !voice.sawWithin("refused", time.Second) {
		t.Fatal(voice.dump())
	}
	call.onFunction("fast_tool", "fn-5", `{"server":"homeassistant","tool":"get_state","args":{"entity_id":"lock.front"}}`)
	if !voice.sawWithin("refused", time.Second) {
		t.Fatal(voice.dump())
	}

	delegatedAt := time.Now()
	call.onFunction("delegate_to_mario", "fn-6", `{"request":"prenota il tagliando","deliver_via":"whatsapp"}`)
	if time.Since(delegatedAt) > time.Second || delegated.n() != 2 {
		t.Fatal("delegate blocked")
	}
	if !voice.saw("queued") {
		t.Fatal(voice.dump())
	}
}

func TestUnavailableKeepsTheCallUp(t *testing.T) {
	voice := &scriptVoice{provider: "xai"}
	fast := &Fast{Timeout: time.Second, Run: func(context.Context, string, string, map[string]any) (map[string]any, error) {
		return nil, errUnavailable
	}}
	call := &talk{ctx: context.Background(), voice: voice, fast: fast, pacer: &Pacer{}}
	call.onFunction("fast_tool", "fn-1", `{"server":"googleworkspace","tool":"list_events","args":{}}`)
	if !voice.sawWithin(unavailableLine, time.Second) || !voice.saw("unavailable") {
		t.Fatal(voice.dump())
	}
	if call.stop != nil {
		t.Fatal("the call was dropped")
	}
}

func TestInjectWaitsForSilenceAndBargeInTruncates(t *testing.T) {
	voice := &scriptVoice{provider: "xai"}
	call := &talk{ctx: context.Background(), voice: voice, pacer: &Pacer{}, callerSpeaking: true}
	call.Inject("martedì alle 10", false)
	if voice.dump() != "" {
		t.Fatal(voice.dump())
	}
	call.handleEvent(map[string]any{"type": "input_audio_buffer.speech_stopped"})
	if !voice.saw("[risultato da mario] martedì alle 10") || !voice.saw(`"type":"response.create"`) {
		t.Fatal(voice.dump())
	}
	call.pacer.Push(bytes.Repeat([]byte{1}, slin16Bytes*3))
	if _, ok := call.pacer.Take(); !ok {
		t.Fatal("expected played audio")
	}
	call.mu.Lock()
	call.itemID = "item_1"
	call.mu.Unlock()
	started := time.Now()
	call.handleEvent(map[string]any{"type": "input_audio_buffer.speech_started"})
	if time.Since(started) > 200*time.Millisecond {
		t.Fatal("barge-in was slow")
	}
	if !voice.saw(`"audio_end_ms":20`) || !voice.saw(`"item_id":"item_1"`) {
		t.Fatal(voice.dump())
	}
	if _, ok := call.pacer.Take(); ok {
		t.Fatal("audio kept playing after barge-in")
	}
}

func TestCallEndedCarriesTranscriptAndOutcome(t *testing.T) {
	ari := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer ari.Close()
	outbound := newTestOutbound(ari, `{"destAllowlist":["+390000000000"],"maxCallsPerDay":5,"maxConcurrent":1,"maxCallSeconds":60}`)
	outbound.DialVoice = func(context.Context, Config, string) (Voice, error) {
		return &scriptVoice{provider: "xai"}, nil
	}
	outbound.Events.mu.Lock()
	outbound.Events.up = true
	outbound.Events.mu.Unlock()
	result, err := outbound.Prepare(map[string]any{"to": "+390000000000", "mode": "conversation", "purpose": "appuntamento"})
	if err != nil {
		t.Fatal(err)
	}
	id := result["call_id"].(string)
	call := outbound.getTalk(id)
	call.voice = &scriptVoice{provider: "xai"}
	close(call.ready)
	call.addTurn("caller", "domani pomeriggio")
	call.addTurn("agent", openingLine)
	ackOutcome(call, "agreed", "martedì alle 10")
	call.onFunction("end_call", "fn-2", `{}`)
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("end_call hung up before playback")
	}
	call.handleEvent(map[string]any{"type": "response.done"})
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("response.done hung up")
	}
	call.handleEvent(map[string]any{"type": "response.output_audio.done"})
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.State != "ended" || finished.Outcome != "agreed" || finished.Details != "martedì alle 10" {
		t.Fatalf("%+v %v", finished, ok)
	}
	if len(finished.Turns) != 2 || finished.Turns[0]["role"] != "caller" || finished.Turns[0]["at"] == "" || finished.Turns[1]["role"] != "agent" {
		t.Fatalf("%+v", finished.Turns)
	}
	blob := queuedEvents(outbound)
	if !strings.Contains(blob, `"name":"call.ended"`) || !strings.Contains(blob, `"outcome":"agreed"`) || !strings.Contains(blob, "martedì alle 10") || !strings.Contains(blob, openingLine) {
		t.Fatal(blob)
	}
}

func TestOutsideProposalMustDelegateToMario(t *testing.T) {
	text := voiceInstructions("mario", "prenotare domani alle 20:30 per 2 persone", "nome Antonio Molinari")
	for _, needle := range []string{
		"DEVI chiamare il tool delegate_to_mario",
		"richiesta strutturale",
		"Una domanda non è una richiesta strutturale",
		"non dire «verifico», «devo chiedere»",
		"non ripetere meccanicamente tutti i dettagli",
		"Conferma in una frase breve",
		"dettaglio da aggiungere",
		"saluta in una frase corta e riaggancia subito",
		"pending, mai agreed",
		"proposte ricevute",
		"set_outcome",
		"ack",
	} {
		if strings.Contains(text, "confermi?") || strings.Contains(text, "riepilogo con data, ora, persone e nome") {
			t.Fatal(text)
		}
		if !strings.Contains(text, needle) {
			t.Fatal(needle)
		}
	}
	outbound, id, call := conversationFixture(t)
	if !strings.Contains(call.instructions, "DEVI chiamare il tool delegate_to_mario") {
		t.Fatal(call.instructions)
	}
	call.handleEvent(map[string]any{"type": "conversation.item.input_audio_transcription.completed", "transcript": "solo alle 21 con caparra"})
	call.handleEvent(map[string]any{"type": "response.output_audio_transcript.done", "transcript": "Devo chiedere, verifico e vi richiamo"})
	seen, ok := outbound.Registry.Get(id)
	if !ok || seen.State == "ended" {
		t.Fatalf("%+v", seen)
	}
	body := view(seen, time.Now())
	pending, _ := body["pending_requests"].([]any)
	if len(pending) != 1 {
		t.Fatalf("%#v", body["pending_requests"])
	}
	item, _ := pending[0].(map[string]string)
	if item["request"] != "solo alle 21 con caparra" || item["deliver_via"] != "whatsapp" || item["request_id"] == "" {
		t.Fatalf("%#v", pending[0])
	}
	if strings.Count(queuedEvents(outbound), `"name":"call.request"`) != 1 || !strings.Contains(queuedEvents(outbound), "solo alle 21 con caparra") {
		t.Fatal(queuedEvents(outbound))
	}
	call.onFunction("delegate_to_mario", "fn-1", `{"request":"solo alle 21 con caparra","deliver_via":"whatsapp"}`)
	if strings.Count(queuedEvents(outbound), `"name":"call.request"`) != 1 {
		t.Fatal(queuedEvents(outbound))
	}
}

func TestHangupWaitsUntilGoodbyePlaybackEnds(t *testing.T) {
	outbound, id, call := conversationFixture(t)
	voice := &scriptVoice{provider: "xai"}
	call.voice = voice
	ackOutcome(call, "agreed", "domani alle 20:30, 2 persone, Antonio Molinari")
	call.onFunction("end_call", "fn-end", `{}`)
	if voice.saw(`"type":"response.create"`) || !voice.saw("function_call_output") {
		t.Fatal(voice.dump())
	}
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("end_call hung up")
	}
	call.handleEvent(map[string]any{"type": "response.done"})
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("response.done hung up")
	}
	call.pacer.Push(bytes.Repeat([]byte{9}, slin16Bytes*3))
	call.handleEvent(map[string]any{"type": "response.done"})
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("response.done hung up with audio still buffered")
	}
	call.handleEvent(map[string]any{"type": "response.output_audio.done"})
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("hung up with audio still buffered")
	}
	for {
		if _, ok := call.pacer.Take(); !ok {
			break
		}
	}
	call.mu.Lock()
	call.lastWrite = time.Now()
	call.mu.Unlock()
	call.maybeHangup()
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("hung up before the last frame finished playing")
	}
	call.mu.Lock()
	call.lastWrite = time.Now().Add(-30 * time.Millisecond)
	call.mu.Unlock()
	call.maybeHangup()
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.State != "ended" || finished.EndReason != "agent_hangup" || finished.Outcome != "agreed" {
		t.Fatalf("%+v", finished)
	}
}

func TestShortGoodbyePlaysBeforeHangup(t *testing.T) {
	outbound, id, call := conversationFixture(t)
	call.pacer.Push(bytes.Repeat([]byte{9}, 100))
	ackOutcome(call, "declined", "nessun tavolo")
	call.onFunction("end_call", "fn-end", `{}`)
	call.handleEvent(map[string]any{"type": "response.output_audio.done"})
	if _, ok := call.pacer.Take(); ok {
		t.Fatal("a short tail is not a full frame")
	}
	if call.pacer.Pending() == 0 {
		t.Fatal("the tail was dropped")
	}
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("hung up before the tail")
	}
	tail, ok := call.pacer.TakeClosing()
	if !ok || len(tail) != slin16Bytes || call.pacer.Pending() != 0 {
		t.Fatalf("tail %d pending %d", len(tail), call.pacer.Pending())
	}
	call.maybeHangup()
	finished, _ := outbound.Registry.Get(id)
	if finished.State != "ended" || finished.Outcome != "declined" {
		t.Fatalf("%+v", finished)
	}
}

func TestUnauthorizedAlternativeStaysPending(t *testing.T) {
	outbound, id, call := conversationFixture(t)
	call.handleEvent(map[string]any{"type": "conversation.item.input_audio_transcription.completed", "transcript": "solo alle 21 con caparra"})
	call.handleEvent(map[string]any{"type": "response.output_audio_transcript.done", "transcript": "Devo chiedere, verifico"})
	ackOutcome(call, "agreed", "domani alle 20:30, 2 persone, Antonio Molinari")
	call.onFunction("end_call", "fn-end", `{}`)
	call.handleEvent(map[string]any{"type": "response.done"})
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("response.done hung up")
	}
	call.handleEvent(map[string]any{"type": "response.output_audio.done"})
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.State != "ended" || finished.Outcome != "pending" {
		t.Fatalf("%+v", finished)
	}
	if !strings.Contains(finished.Details, "solo alle 21 con caparra") || !strings.Contains(finished.Details, "20:30") || !strings.Contains(finished.Details, "Antonio Molinari") {
		t.Fatal(finished.Details)
	}
	blob := queuedEvents(outbound)
	if !strings.Contains(blob, `"outcome":"pending"`) || !strings.Contains(blob, "Proposta: solo alle 21 con caparra") {
		t.Fatal(blob)
	}
}

func TestEndedCallKeepsTranscriptAndLogsWithoutSecrets(t *testing.T) {
	outbound, id, call := conversationFixture(t)
	call.handleEvent(map[string]any{"type": "conversation.item.input_audio_transcription.completed", "transcript": "domani alle 20:30 per due, nome Antonio Molinari"})
	call.handleEvent(map[string]any{"type": "response.output_audio_transcript.done", "transcript": "Riepilogo: domani alle 20:30, due persone, Antonio Molinari. Confermi? Buonasera."})
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	ackOutcome(call, "pending", "data domani, ora 20:30, persone 2, nome Antonio Molinari. Proposta: solo alle 21. sk-test-secret")
	call.onFunction("end_call", "fn-end", `{}`)
	call.handleEvent(map[string]any{"type": "response.output_audio.done"})
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.Outcome != "pending" {
		t.Fatalf("%+v", finished)
	}
	if len(finished.Turns) != 2 || finished.Turns[0]["role"] != "caller" || finished.Turns[1]["role"] != "agent" {
		t.Fatalf("%+v", finished.Turns)
	}
	for _, turn := range finished.Turns {
		if turn["at"] == "" || turn["text"] == "" {
			t.Fatalf("%+v", turn)
		}
	}
	body := view(finished, time.Now())
	details, _ := body["details"].(map[string]any)
	text, _ := details["text"].(string)
	if body["outcome"] != "pending" || details["inferred"] != false || !strings.Contains(text, "ora 20:30") || !strings.Contains(text, "persone 2") {
		t.Fatalf("%#v", body)
	}
	blob := queuedEvents(outbound)
	for _, needle := range []string{`"name":"call.ended"`, `"outcome":"pending"`, `"role":"caller"`, `"role":"agent"`, `"at":"`, "Antonio Molinari", "solo alle 21"} {
		if !strings.Contains(blob, needle) {
			t.Fatal(needle, blob)
		}
	}
	line := buf.String()
	if !strings.Contains(line, "call.ended sent") || !strings.Contains(line, "call_id="+id) || !strings.Contains(line, "outcome=pending") || !strings.Contains(line, "end_reason=agent_hangup") || !strings.Contains(line, "transcript_chars=") || strings.Contains(line, "transcript_chars=0") {
		t.Fatal(line)
	}
	for _, secret := range []string{"+390000000000", "sk-test-secret", "Antonio Molinari", "solo alle 21", "20:30"} {
		if strings.Contains(line, secret) {
			t.Fatalf("journal leaked %s in %s", secret, line)
		}
	}
}

func TestSayInjectAndHangupAck(t *testing.T) {
	ari := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer ari.Close()
	outbound := newTestOutbound(ari, `{"destAllowlist":["+390000000000"],"maxCallsPerDay":5,"maxConcurrent":1,"maxCallSeconds":60}`)
	outbound.DialVoice = func(context.Context, Config, string) (Voice, error) {
		return &scriptVoice{provider: "xai"}, nil
	}
	result, err := outbound.Prepare(map[string]any{"to": "+390000000000", "mode": "conversation", "purpose": "avviso"})
	if err != nil {
		t.Fatal(err)
	}
	id := result["call_id"].(string)
	call := outbound.getTalk(id)
	voice := &scriptVoice{provider: "xai"}
	call.voice = voice
	close(call.ready)
	if err := outbound.commandTalk("say", map[string]any{"call_id": id, "text": "ciao"}); err != nil {
		t.Fatal(err)
	}
	if err := outbound.commandTalk("inject", map[string]any{"call_id": id, "text": "Mario conferma"}); err != nil {
		t.Fatal(err)
	}
	if !voice.saw("ciao") || !voice.saw("[risultato da mario] Mario conferma") {
		t.Fatal(voice.dump())
	}
	if err := outbound.commandTalk("hangup", map[string]any{"call_id": id}); err != nil {
		t.Fatal(err)
	}
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.State != "ended" {
		t.Fatalf("%+v", finished)
	}
}

func TestAgentHangupWaitsForOutcomeAckAndKeepsTranscript(t *testing.T) {
	outbound, id, call := conversationFixture(t)
	voice := &scriptVoice{provider: "xai"}
	call.voice = voice
	outbound.Registry.BindChannel(id, "chan-agent", true)
	call.channelID = "chan-agent"
	call.onFunction("end_call", "fn-early", `{}`)
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("hung up before set_outcome")
	}
	if !voice.saw("set_outcome_required") {
		t.Fatal(voice.dump())
	}
	call.handleEvent(map[string]any{"type": "conversation.item.input_audio_transcription.updated", "item_id": "in-1", "transcript": "domani alle"})
	call.handleEvent(map[string]any{"type": "conversation.item.input_audio_transcription.completed", "item_id": "in-1", "transcript": "domani alle 20:30 per due"})
	call.handleEvent(map[string]any{"type": "response.output_audio_transcript.delta", "item_id": "out-1", "delta": "Riepilogo: "})
	call.handleEvent(map[string]any{"type": "response.output_audio_transcript.done", "item_id": "out-1", "transcript": "Riepilogo: domani alle 20:30, due persone. Confermi? Buonasera."})
	ackOutcome(call, "agreed", "domani alle 20:30, 2 persone, Antonio Molinari")
	if current, _ := outbound.Registry.Get(id); current.State == "ended" {
		t.Fatal("set_outcome hung up")
	}
	call.onFunction("end_call", "fn-end", `{}`)
	call.handleEvent(map[string]any{"type": "response.output_audio.done"})
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.State != "ended" || finished.Outcome != "agreed" || finished.Inferred {
		t.Fatalf("%+v", finished)
	}
	if len(finished.Turns) != 2 || finished.Turns[0]["role"] != "caller" || finished.Turns[0]["text"] != "domani alle 20:30 per due" || finished.Turns[0]["at"] == "" {
		t.Fatalf("%+v", finished.Turns)
	}
	if finished.Turns[1]["role"] != "agent" || finished.Turns[1]["text"] != "Riepilogo: domani alle 20:30, due persone. Confermi? Buonasera." {
		t.Fatalf("%+v", finished.Turns)
	}
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	before := strings.Count(queuedEvents(outbound), `"name":"call.ended"`)
	if !outbound.HandleGone("chan-agent") {
		t.Fatal("channel gone was ignored")
	}
	blob := queuedEvents(outbound)
	if strings.Count(blob, `"name":"call.ended"`) != before || !strings.Contains(blob, `"inferred":false`) || !strings.Contains(blob, `"role":"caller"`) || !strings.Contains(blob, "domani alle 20:30 per due") {
		t.Fatal(blob)
	}
	line := buf.String()
	if strings.Contains(line, "domani alle 20:30") || strings.Contains(line, "+390000000000") {
		t.Fatal(line)
	}
}

func TestCallerHangupInfersOutcomeFromTranscript(t *testing.T) {
	outbound, id, call := conversationFixture(t)
	var sawPurpose string
	var sawTurns int
	outbound.Infer = func(purpose string, turns []map[string]string) (string, string, bool) {
		sawPurpose = purpose
		sawTurns = len(turns)
		if turns[0]["role"] != "caller" || turns[0]["text"] != "non c'è posto alle 20:30, solo alle 21" {
			t.Fatalf("%+v", turns)
		}
		return "pending", "proposta alle 21, 2 persone", true
	}
	call.handleEvent(map[string]any{"type": "conversation.item.input_audio_transcription.completed", "item_id": "in-2", "transcript": "non c'è posto alle 20:30, solo alle 21"})
	call.handleEvent(map[string]any{"type": "response.output_audio_transcript.done", "item_id": "out-2", "transcript": "Capito, verifico con Mario."})
	outbound.Registry.BindChannel(id, "chan-caller", true)
	call.channelID = "chan-caller"
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	if !outbound.HandleGone("chan-caller") {
		t.Fatal("caller hangup was ignored")
	}
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.Outcome != "pending" || !finished.Inferred || sawTurns != 2 || !strings.Contains(sawPurpose, "20:30") {
		t.Fatalf("%+v purpose %q turns %d", finished, sawPurpose, sawTurns)
	}
	if !strings.Contains(finished.Details, "proposta alle 21") || len(finished.Turns) != 2 {
		t.Fatalf("%+v", finished)
	}
	blob := queuedEvents(outbound)
	if strings.Count(blob, `"name":"call.ended"`) != 1 || !strings.Contains(blob, `"inferred":true`) || !strings.Contains(blob, `"role":"agent"`) {
		t.Fatal(blob)
	}
	line := buf.String()
	if !strings.Contains(line, "outcome=pending") || !strings.Contains(line, "transcript_chars=") || strings.Contains(line, "transcript_chars=0") || strings.Contains(line, "proposta alle 21") || strings.Contains(line, "+390000000000") {
		t.Fatal(line)
	}
}

func TestUnansweredCallEndsFailedWithoutInference(t *testing.T) {
	outbound, id, call := conversationFixture(t)
	outbound.Infer = func(string, []map[string]string) (string, string, bool) {
		t.Fatal("inferred an unanswered call")
		return "", "", false
	}
	outbound.Registry.BindChannel(id, "chan-missed", false)
	call.channelID = "chan-missed"
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	if !outbound.HandleGone("chan-missed") {
		t.Fatal("missed call was ignored")
	}
	finished, ok := outbound.Registry.Get(id)
	if !ok || finished.Outcome != "failed" || finished.Inferred || len(finished.Turns) != 0 {
		t.Fatalf("%+v", finished)
	}
	blob := queuedEvents(outbound)
	if strings.Count(blob, `"name":"call.ended"`) != 1 || !strings.Contains(blob, `"outcome":"failed"`) || !strings.Contains(blob, `"turns":[]`) || !strings.Contains(blob, `"inferred":false`) {
		t.Fatal(blob)
	}
	line := buf.String()
	if !strings.Contains(line, "outcome=failed") || !strings.Contains(line, "transcript_chars=0") || strings.Contains(line, "+390000000000") {
		t.Fatal(line)
	}
}

func TestVoiceSessionMatchesOfficialShape(t *testing.T) {
	cfg := Config{XAIVoice: "eve", OpenAIVoice: "alloy", VadSilence: 400 * time.Millisecond, HomeEntity: "light.studio"}
	raw, _ := json.Marshal(xaiSession(cfg, "istruzioni"))
	body := string(raw)
	for _, needle := range []string{`"voice":"eve"`, `"type":"server_vad"`, `"type":"audio/pcm"`, `"rate":16000`, `"transport":"binary"`, `"model":"grok-transcribe"`, `"language_hint":"it"`, `"effort":"none"`, `"name":"fast_tool"`, `"name":"delegate_to_mario"`, `"name":"set_outcome"`, `"name":"end_call"`} {
		if !strings.Contains(body, needle) {
			t.Fatal(needle, body)
		}
	}
	if strings.Contains(body, "silence_duration_ms") {
		t.Fatal(body)
	}
	openAI, _ := json.Marshal(openaiSession(cfg, "istruzioni"))
	text := string(openAI)
	for _, needle := range []string{`"type":"realtime"`, `"rate":24000`, `"silence_duration_ms":400`, `"type":"server_vad"`, `"voice":"alloy"`} {
		if !strings.Contains(text, needle) {
			t.Fatal(needle, text)
		}
	}
	if strings.Contains(text, `"transport"`) {
		t.Fatal(text)
	}
	if xaiRealtimeURL != "wss://api.x.ai/v1/realtime" || openaiRealtimeURL != "wss://api.openai.com/v1/realtime" {
		t.Fatal("endpoint")
	}
}

func TestDialSessionDoesNotPutTheKeyInThePayload(t *testing.T) {
	key := "xai-test-key"
	var auth string
	var payload string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth = r.Header.Get("Authorization")
		conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
		if err != nil {
			return
		}
		defer conn.Close(websocket.StatusNormalClosure, "")
		_, data, err := conn.Read(r.Context())
		if err != nil {
			return
		}
		payload = string(data)
		_ = conn.Write(r.Context(), websocket.MessageText, []byte(`{"type":"session.updated"}`))
		<-r.Context().Done()
	}))
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	voice, err := dialSession(ctx, "ws"+strings.TrimPrefix(server.URL, "http"), key, "xai", 16000, xaiSession(Config{XAIVoice: "eve"}, "ciao"))
	if err != nil {
		t.Fatal(err)
	}
	defer voice.Close()
	if auth != "Bearer "+key {
		t.Fatal("authorization header")
	}
	if strings.Contains(payload, key) {
		t.Fatal("key leaked into session.update")
	}
	if redactErr(context.DeadlineExceeded, key).Error() == "" {
		t.Fatal("redact")
	}
	if strings.Contains(redactErr(errContains(key), key).Error(), key) {
		t.Fatal("redact kept the key")
	}
}

func TestMediaHubClaimsTheUUID(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	hub := &MediaHub{}
	got := make(chan net.Conn, 1)
	id := bytes.Repeat([]byte{0xab}, 16)
	hub.Expect("abababababababababababababababab", func(conn net.Conn) { got <- conn })
	go (&AudioSocket{Registry: NewRegistry(), Metrics: NewMetrics(), Hub: hub}).Serve(ln)
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := WriteFrame(conn, typeUUID, id); err != nil {
		t.Fatal(err)
	}
	select {
	case media := <-got:
		media.Close()
	case <-time.After(time.Second):
		t.Fatal("uuid was not claimed")
	}
}

func TestResample16kTo24k(t *testing.T) {
	in := make([]byte, 320*2)
	out := resamplePCM(in, 16000, 24000)
	if len(out) != 480*2 {
		t.Fatalf("%d", len(out))
	}
	if len(resamplePCM(in, 16000, 16000)) != len(in) {
		t.Fatal("same rate")
	}
}

func conversationFixture(t *testing.T) (*Outbound, string, *talk) {
	t.Helper()
	ari := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(ari.Close)
	outbound := newTestOutbound(ari, `{"destAllowlist":["+390000000000"],"maxCallsPerDay":5,"maxConcurrent":1,"maxCallSeconds":60}`)
	outbound.DialVoice = func(context.Context, Config, string) (Voice, error) {
		return &scriptVoice{provider: "xai"}, nil
	}
	outbound.Events.mu.Lock()
	outbound.Events.up = true
	outbound.Events.mu.Unlock()
	result, err := outbound.Prepare(map[string]any{
		"to":      "+390000000000",
		"mode":    "conversation",
		"purpose": "prenotare domani alle 20:30 per 2 persone",
		"context": "nome Antonio Molinari",
	})
	if err != nil {
		t.Fatal(err)
	}
	id := result["call_id"].(string)
	call := outbound.getTalk(id)
	call.voice = &scriptVoice{provider: "xai"}
	outbound.NoGrace = true
	close(call.ready)
	return outbound, id, call
}

func ackOutcome(call *talk, outcome, details string) {
	raw, _ := json.Marshal(map[string]string{"outcome": outcome, "details": details})
	call.onFunction("set_outcome", "fn-outcome", string(raw))
}

func queuedEvents(outbound *Outbound) string {
	outbound.Events.mu.Lock()
	defer outbound.Events.mu.Unlock()
	var b strings.Builder
	for _, item := range outbound.Events.unacked {
		b.Write(item.body)
		b.WriteByte('\n')
	}
	return b.String()
}

type scriptVoice struct {
	mu       sync.Mutex
	sent     []string
	provider string
}

func (s *scriptVoice) Provider() string { return s.provider }
func (s *scriptVoice) Send(_ context.Context, payload any) error {
	raw, _ := json.Marshal(payload)
	s.mu.Lock()
	s.sent = append(s.sent, string(raw))
	s.mu.Unlock()
	return nil
}
func (s *scriptVoice) WritePCM(context.Context, []byte) error { return nil }
func (s *scriptVoice) Read(ctx context.Context) (VoiceMsg, error) {
	<-ctx.Done()
	return VoiceMsg{}, ctx.Err()
}
func (s *scriptVoice) Close() error { return nil }

func (s *scriptVoice) dump() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return strings.Join(s.sent, "\n")
}

func (s *scriptVoice) saw(needle string) bool {
	return strings.Contains(s.dump(), needle)
}

func (s *scriptVoice) sawWithin(needle string, wait time.Duration) bool {
	deadline := time.Now().Add(wait)
	for time.Now().Before(deadline) {
		if s.saw(needle) {
			return true
		}
		time.Sleep(5 * time.Millisecond)
	}
	return s.saw(needle)
}

type atomicCount struct {
	mu sync.Mutex
	v  int
}

func (c *atomicCount) add() {
	c.mu.Lock()
	c.v++
	c.mu.Unlock()
}

func (c *atomicCount) n() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.v
}

type keyError struct{ key string }

func (e keyError) Error() string { return "dial " + e.key }

func errContains(key string) error { return keyError{key: key} }
