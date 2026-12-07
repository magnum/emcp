package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

type talk struct {
	id           string
	to           string
	purpose      string
	context      string
	persona      string
	seconds      int
	instructions string
	mediaRaw     [16]byte
	mediaText    string
	channelID    string
	bridgeID     string
	voice        Voice
	modelUp      bool
	pacer        *Pacer
	fast         *Fast
	ctx          context.Context
	cancel       context.CancelFunc
	ready        chan struct{}
	once         sync.Once
	fail         error

	mu             sync.Mutex
	callerSpeaking bool
	itemID         string
	queue          []queuedLine
	turns          []map[string]string
	outcome        string
	details        string
	outcomeAcked   bool
	inferred       bool
	requests       []string
	pending        []map[string]string
	closing        bool
	audioDone      bool
	hung           bool
	delegated      bool
	proposal       bool
	proposalText   string
	lastWrite      time.Time
	speechStopped  time.Time
	metrics        *Metrics
	stop           func(reason string)
	delegateFn     func(request, via string) bool
}

type queuedLine struct {
	text     string
	verbatim bool
}

func (o *Outbound) modelReady() bool {
	if o != nil && o.DialVoice != nil {
		return true
	}
	return o != nil && (o.Config.XAIKey != "" || o.Config.OpenAIKey != "")
}

func (o *Outbound) prepareConversation(args map[string]any) (map[string]any, error) {
	if !o.modelReady() {
		return nil, errors.New("model_unconfigured")
	}
	purpose := strings.TrimSpace(stringArg(args, "purpose"))
	if purpose == "" || len([]rune(purpose)) > 500 {
		return nil, errors.New("purpose_required")
	}
	contextText := stringArg(args, "context")
	if len([]rune(contextText)) > 4000 {
		return nil, errors.New("context_too_long")
	}
	persona := stringArg(args, "persona")
	if persona == "" {
		persona = "mario"
	}
	if persona != "mario" && persona != "segreteria" {
		return nil, errors.New("persona")
	}
	number := normalizeE164(stringArg(args, "to"))
	policy, err := o.policy()
	if err != nil {
		return nil, err
	}
	if err := destinationAllowed(policy.DestAllowlist, number); err != nil {
		return nil, err
	}
	if o.ARI == nil || o.Config.ARIURL == "" {
		return nil, errors.New("ari_unconfigured")
	}
	limit := policy.MaxConcurrent
	if limit < 1 {
		limit = 1
	}
	if o.Registry.CountActive() >= limit {
		return nil, errors.New("max_concurrent")
	}
	if err := o.reserveDay(policy.MaxCallsPerDay); err != nil {
		return nil, err
	}
	id, err := newCallID()
	if err != nil {
		o.releaseDay()
		return nil, err
	}
	raw, text, err := newUUID()
	if err != nil {
		o.releaseDay()
		return nil, err
	}
	seconds := boundSeconds(intArg(args, "max_seconds"), policy.MaxCallSeconds)
	ctx, cancel := context.WithCancel(context.Background())
	call := &talk{
		id:           id,
		to:           number,
		purpose:      purpose,
		context:      contextText,
		persona:      persona,
		seconds:      seconds,
		instructions: voiceInstructions(persona, purpose, contextText),
		mediaRaw:     raw,
		mediaText:    text,
		pacer:        &Pacer{},
		fast:         o.Fast,
		ctx:          ctx,
		cancel:       cancel,
		ready:        make(chan struct{}),
		metrics:      o.metrics(),
		stop:         func(reason string) { o.finishTalk(id, reason) },
		delegateFn:   func(request, via string) bool { return o.rememberRequest(id, request, via) },
	}
	o.Registry.Up(Call{ID: id, Direction: "outbound", To: number, State: "dialing"})
	o.mu.Lock()
	if o.talks == nil {
		o.talks = map[string]*talk{}
	}
	o.talks[id] = call
	o.mu.Unlock()
	return map[string]any{"call_id": id, "status": "dialing"}, nil
}

func boundSeconds(seconds, cap int) int {
	if seconds < 30 || seconds > 900 {
		seconds = cap
	}
	if cap > 0 && seconds > cap {
		seconds = cap
	}
	if seconds <= 0 {
		return 60
	}
	return seconds
}

func (o *Outbound) runTalk(id string) {
	call := o.getTalk(id)
	if call == nil {
		return
	}
	if o.Config.Prewarm {
		go call.ensureVoice(o)
	}
	channelID, err := o.originate(id, call.to)
	if err != nil {
		o.finishTalk(id, "originate_failed")
		return
	}
	o.mu.Lock()
	if current := o.talks[id]; current != nil {
		current.channelID = channelID
	}
	o.mu.Unlock()
	o.Registry.BindChannel(id, channelID, false)
	o.emit("call.started", id, call.to, 0, "", call.purpose, nil, nil)
	time.AfterFunc(time.Duration(call.seconds)*time.Second, func() {
		o.finishTalk(id, "max_seconds")
	})
}

func (o *Outbound) answerTalk(ctx context.Context, id string, event stasisEvent) {
	call := o.getTalk(id)
	if call == nil {
		return
	}
	o.mu.Lock()
	call.channelID = event.Channel.ID
	o.mu.Unlock()
	o.Registry.BindChannel(id, event.Channel.ID, true)
	call.ensureVoice(o)
	if call.voice == nil {
		o.finishTalk(id, "model_unavailable")
		return
	}
	if _, status, err := o.ARI.do(ctx, http.MethodPost, "/channels/"+url.PathEscape(event.Channel.ID)+"/answer", nil); err != nil || (status >= 400 && status != http.StatusConflict) {
		o.finishTalk(id, "answer_failed")
		return
	}
	hexID := hex.EncodeToString(call.mediaRaw[:])
	got := make(chan net.Conn, 1)
	if o.Hub != nil {
		o.Hub.Expect(hexID, func(conn net.Conn) {
			if tcp, ok := conn.(*net.TCPConn); ok {
				_ = tcp.SetNoDelay(true)
			}
			got <- conn
		})
	}
	mediaID, err := o.ARI.externalMedia(ctx, call.mediaText)
	if err != nil {
		if o.Hub != nil {
			o.Hub.Cancel(hexID)
		}
		o.finishTalk(id, "media_failed")
		return
	}
	o.Registry.BindMedia(id, mediaID)
	bridgeID, err := o.ARI.createBridge(ctx)
	if err != nil {
		o.finishTalk(id, "media_failed")
		return
	}
	o.mu.Lock()
	call.bridgeID = bridgeID
	o.mu.Unlock()
	joined := event.Channel.ID + "," + mediaID
	path := "/bridges/" + url.PathEscape(bridgeID) + "/addChannel?channel=" + url.QueryEscape(joined)
	if _, status, err := o.ARI.do(ctx, http.MethodPost, path, nil); err != nil || status >= 400 {
		o.finishTalk(id, "media_failed")
		return
	}
	if o.Hub != nil {
		select {
		case conn := <-got:
			go call.pump(conn)
		case <-ctx.Done():
			o.finishTalk(id, "media_failed")
			return
		case <-time.After(3 * time.Second):
			o.Hub.Cancel(hexID)
			o.finishTalk(id, "media_timeout")
			return
		}
	}
	_ = call.voice.Send(call.ctx, map[string]any{"type": "response.create"})
	call.flush()
}

func (call *talk) ensureVoice(o *Outbound) {
	call.once.Do(func() {
		defer close(call.ready)
		dial := o.DialVoice
		if dial == nil {
			dial = dialVoice
		}
		voice, err := dial(call.ctx, o.Config, call.instructions)
		if err != nil {
			log.Print(redactErr(err, o.Config.XAIKey, o.Config.OpenAIKey))
			call.fail = err
			return
		}
		call.voice = voice
		call.modelUp = true
		if call.metrics != nil {
			call.metrics.ModelSessions.Add(1)
		}
	})
	<-call.ready
}

func (call *talk) pump(conn net.Conn) {
	defer conn.Close()
	go call.readSocket(conn)
	go call.readModel()
	call.writeAudio(conn)
}

func (call *talk) readSocket(conn net.Conn) {
	for {
		frame, err := ReadFrame(conn)
		if err != nil {
			return
		}
		switch frame.Type {
		case typeHangup:
			if call.stop != nil {
				call.stop("caller_hangup")
			}
			return
		case typeDTMF:
			continue
		default:
			if isAudio(frame.Type) && call.voice != nil {
				_ = call.voice.WritePCM(call.ctx, frame.Payload)
			}
		}
	}
}

func (call *talk) readModel() {
	if call.voice == nil {
		return
	}
	for {
		msg, err := call.voice.Read(call.ctx)
		if err != nil {
			return
		}
		if len(msg.PCM) > 0 {
			call.pacer.Push(msg.PCM)
			call.mu.Lock()
			if call.closing {
				call.audioDone = false
			}
			call.mu.Unlock()
		}
		if msg.JSON != nil {
			call.handleEvent(msg.JSON)
		}
	}
}

func (call *talk) writeAudio(conn net.Conn) {
	ticker := time.NewTicker(20 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-call.ctx.Done():
			return
		case <-ticker.C:
			frame, ok := call.pacer.Take()
			if !ok && call.playbackClosing() {
				frame, ok = call.pacer.TakeClosing()
			}
			if !ok {
				if call.playbackClosing() {
					call.maybeHangup()
				}
				continue
			}
			call.mu.Lock()
			call.lastWrite = time.Now()
			call.mu.Unlock()
			call.noteFirstAudio()
			if err := WriteFrame(conn, typeSlin16, frame); err != nil {
				return
			}
		}
	}
}

func (call *talk) noteFirstAudio() {
	call.mu.Lock()
	started := call.speechStopped
	call.speechStopped = time.Time{}
	metrics := call.metrics
	call.mu.Unlock()
	if !started.IsZero() && metrics != nil {
		metrics.ObserveTurn(float64(time.Since(started).Milliseconds()))
	}
}

func (call *talk) handleEvent(event map[string]any) {
	kind, _ := event["type"].(string)
	switch kind {
	case "input_audio_buffer.speech_started":
		call.mu.Lock()
		call.callerSpeaking = true
		itemID := call.itemID
		call.itemID = ""
		call.mu.Unlock()
		played := 0
		if call.pacer != nil {
			played = call.pacer.Flush()
		}
		if itemID != "" && call.voice != nil {
			_ = call.voice.Send(call.ctx, truncateItem(itemID, played))
		}
	case "input_audio_buffer.speech_stopped":
		call.mu.Lock()
		call.callerSpeaking = false
		call.speechStopped = time.Now()
		call.mu.Unlock()
		call.flush()
	case "response.output_item.added":
		if item, ok := event["item"].(map[string]any); ok {
			if id, _ := item["id"].(string); id != "" {
				call.mu.Lock()
				call.itemID = id
				call.mu.Unlock()
			}
		}
	case "response.output_audio.done":
		call.noteAudioComplete(true)
	case "response.done":
		// Generation finished. This is not a hangup: the pacer may still be
		// playing. It only means no more audio is coming once some exists.
		call.noteAudioComplete(false)
	case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
		call.upsertTurn("agent", stringField(event, "item_id"), stringField(event, "delta"), false)
	case "response.output_audio_transcript.done", "response.audio_transcript.done":
		text := firstText(event, "transcript", "text")
		call.upsertTurn("agent", stringField(event, "item_id"), text, true)
		call.maybeDelegate(text)
	case "conversation.item.input_audio_transcription.updated", "conversation.item.input_audio_transcription.completed":
		call.upsertTurn("caller", stringField(event, "item_id"), firstText(event, "transcript", "text"), true)
	case "response.function_call_arguments.done":
		call.onFunction(stringField(event, "name"), stringField(event, "call_id"), event["arguments"])
	case "error":
		log.Print("voice session error")
	}
}

func (call *talk) onFunction(name, callID string, raw any) {
	args := argMap(raw)
	switch name {
	case "delegate_to_mario":
		call.delegate(callID, stringField(args, "request"), stringField(args, "deliver_via"))
	case "set_outcome":
		outcome := canonicalOutcome(stringField(args, "outcome"))
		if outcome == "" {
			_ = call.functionAck(callID, map[string]any{"ok": false, "error": "outcome_invalid"})
			return
		}
		call.mu.Lock()
		call.outcome = outcome
		call.details = stringField(args, "details")
		call.mu.Unlock()
		if err := call.functionAck(callID, map[string]any{"ok": true}); err != nil {
			return
		}
		call.mu.Lock()
		call.outcomeAcked = true
		call.mu.Unlock()
	case "end_call":
		call.mu.Lock()
		acked := call.outcomeAcked
		call.mu.Unlock()
		if !acked {
			_ = call.functionAck(callID, map[string]any{"ok": false, "error": "set_outcome_required"})
			return
		}
		call.mu.Lock()
		call.closing = true
		call.mu.Unlock()
		_ = call.functionAck(callID, map[string]any{"ok": true})
		call.maybeHangup()
	case "fast_tool":
		call.fastTool(callID, stringField(args, "server"), stringField(args, "tool"), nestedArgs(args["args"]))
	default:
		_ = call.functionOut(callID, map[string]any{"refused": true})
	}
}

func (call *talk) delegate(callID, request, via string) {
	if via == "" {
		via = "whatsapp"
	}
	call.mu.Lock()
	if call.delegated {
		call.mu.Unlock()
		if callID != "" {
			_ = call.functionAck(callID, map[string]any{"accepted": true})
		}
		return
	}
	call.delegated = true
	call.proposal = true
	if strings.TrimSpace(request) != "" {
		call.proposalText = strings.TrimSpace(request)
	}
	call.mu.Unlock()
	accepted := call.enqueue(request, via)
	if callID == "" {
		return
	}
	status := "queued"
	if accepted {
		status = "accepted"
	}
	_ = call.functionOut(callID, map[string]any{status: true})
}

func (call *talk) enqueue(request, via string) bool {
	if call.delegateFn == nil {
		return false
	}
	return call.delegateFn(request, via)
}

func (call *talk) fastTool(callID, server, tool string, args map[string]any) {
	fast := call.fast
	if fast == nil {
		fast = &Fast{Timeout: 1500 * time.Millisecond}
	}
	if !fast.allowed(server, tool, args) {
		_ = call.functionOut(callID, map[string]any{"refused": true})
		return
	}
	if hit, ok := fast.get(server, tool, args); ok {
		_ = call.functionOut(callID, hit)
		return
	}
	call.speakExact(fillerLine)
	go call.awaitTool(callID, fast, server, tool, args)
}

func (call *talk) awaitTool(callID string, fast *Fast, server, tool string, args map[string]any) {
	started := time.Now()
	limit := fast.timeoutFor(server, tool)
	ctx, cancel := context.WithTimeout(call.ctx, limit)
	defer cancel()
	result, err := fast.Call(ctx, server, tool, args)
	if call.metrics != nil {
		call.metrics.ObserveTool(float64(time.Since(started).Milliseconds()))
	}
	if ctx.Err() != nil && call.ctx.Err() == nil {
		_ = call.enqueue(server+"."+tool, "whatsapp")
		call.speakExact(timeoutLine)
		_ = call.functionOut(callID, map[string]any{"timeout": true, "delegated": true})
		return
	}
	if err != nil {
		call.speakExact(unavailableLine)
		_ = call.functionOut(callID, map[string]any{"unavailable": true})
		return
	}
	_ = call.functionOut(callID, result)
}

func (call *talk) speakExact(text string) {
	if call.voice == nil {
		return
	}
	if call.voice.Provider() == "openai" {
		_ = call.voice.Send(call.ctx, map[string]any{
			"type":     "response.create",
			"response": map[string]any{"instructions": "Di' esattamente questa frase e nient'altro: " + text},
		})
		return
	}
	_ = call.voice.Send(call.ctx, forceMessage(text))
}

func (call *talk) functionOut(callID string, result map[string]any) error {
	if err := call.functionAck(callID, result); err != nil {
		return err
	}
	if call.voice == nil {
		return nil
	}
	return call.voice.Send(call.ctx, map[string]any{"type": "response.create"})
}

func (call *talk) functionAck(callID string, result map[string]any) error {
	if call.voice == nil || callID == "" {
		return nil
	}
	raw, _ := json.Marshal(result)
	return call.voice.Send(call.ctx, functionOutput(callID, string(raw)))
}

func (call *talk) Inject(text string, verbatim bool) {
	call.mu.Lock()
	call.queue = append(call.queue, queuedLine{text: text, verbatim: verbatim})
	ready := call.voice != nil && !call.callerSpeaking
	call.mu.Unlock()
	if ready {
		call.flush()
	}
}

func (call *talk) flush() {
	call.mu.Lock()
	if call.callerSpeaking || call.voice == nil {
		call.mu.Unlock()
		return
	}
	items := call.queue
	call.queue = nil
	voice := call.voice
	ctx := call.ctx
	call.mu.Unlock()
	for _, item := range items {
		if item.verbatim {
			if voice.Provider() == "openai" {
				_ = voice.Send(ctx, map[string]any{
					"type":     "response.create",
					"response": map[string]any{"instructions": "Di' esattamente questa frase e nient'altro: " + item.text},
				})
			} else {
				_ = voice.Send(ctx, forceMessage(item.text))
			}
			continue
		}
		_ = voice.Send(ctx, userText("[risultato da mario] "+item.text))
		_ = voice.Send(ctx, map[string]any{"type": "response.create"})
	}
}

func (call *talk) maybeDelegate(text string) {
	if !needsMario(text) {
		return
	}
	request := call.latestCaller()
	if request == "" {
		request = strings.TrimSpace(text)
	}
	call.delegate("", request, "whatsapp")
}

func (call *talk) upsertTurn(role, itemID, text string, replace bool) {
	if replace {
		text = strings.TrimSpace(text)
	}
	if strings.TrimSpace(text) == "" {
		return
	}
	if role != "caller" && role != "agent" {
		return
	}
	call.mu.Lock()
	defer call.mu.Unlock()
	if itemID != "" {
		for i := range call.turns {
			if call.turns[i]["item"] == itemID && call.turns[i]["role"] == role {
				if replace {
					call.turns[i]["text"] = text
				} else {
					call.turns[i]["text"] += text
				}
				return
			}
		}
	}
	turn := map[string]string{
		"role": role,
		"at":   time.Now().UTC().Format(time.RFC3339),
		"text": text,
	}
	if itemID != "" {
		turn["item"] = itemID
	}
	call.turns = append(call.turns, turn)
}

func needsMario(text string) bool {
	folded := strings.ToLower(text)
	for _, phrase := range []string{"verifico", "devo chiedere", "vi richiamo", "ti richiamo"} {
		if strings.Contains(folded, phrase) {
			return true
		}
	}
	return false
}

func (call *talk) latestCaller() string {
	call.mu.Lock()
	defer call.mu.Unlock()
	for i := len(call.turns) - 1; i >= 0; i-- {
		if call.turns[i]["role"] == "caller" {
			return call.turns[i]["text"]
		}
	}
	return ""
}

func (call *talk) noteAudioComplete(forced bool) {
	call.mu.Lock()
	played := !call.lastWrite.IsZero()
	call.mu.Unlock()
	pending := 0
	if call.pacer != nil {
		pending = call.pacer.Pending()
	}
	if !forced && !played && pending == 0 {
		return
	}
	call.mu.Lock()
	call.audioDone = true
	call.mu.Unlock()
	call.maybeHangup()
}

func (call *talk) playbackClosing() bool {
	call.mu.Lock()
	defer call.mu.Unlock()
	return call.closing && call.audioDone
}

func (call *talk) maybeHangup() {
	call.mu.Lock()
	if !call.closing || !call.audioDone || call.hung {
		call.mu.Unlock()
		return
	}
	if call.pacer != nil && call.pacer.Pending() > 0 {
		call.mu.Unlock()
		return
	}
	if !call.lastWrite.IsZero() && time.Since(call.lastWrite) < 20*time.Millisecond {
		call.mu.Unlock()
		return
	}
	call.hung = true
	stop := call.stop
	call.mu.Unlock()
	if stop != nil {
		stop("agent_hangup")
	}
}

func (call *talk) normalizeOutcome() {
	outcome := canonicalOutcome(call.outcome)
	if outcome == "" {
		if call.proposal {
			outcome = "pending"
		} else {
			outcome = "failed"
		}
	}
	if call.proposal && outcome == "agreed" {
		outcome = "pending"
	}
	call.outcome = outcome
	proposal := strings.TrimSpace(call.proposalText)
	if call.proposal && proposal != "" && !strings.Contains(strings.ToLower(call.details), strings.ToLower(proposal)) {
		if strings.TrimSpace(call.details) != "" {
			call.details = strings.TrimSpace(call.details) + ". "
		}
		call.details += "Proposta: " + proposal
	}
}

func canonicalOutcome(outcome string) string {
	switch strings.ToLower(strings.TrimSpace(outcome)) {
	case "agreed", "declined", "pending", "failed":
		return strings.ToLower(strings.TrimSpace(outcome))
	default:
		return ""
	}
}

func (call *talk) addTurn(role, text string) {
	text = strings.TrimSpace(text)
	if text == "" {
		return
	}
	call.mu.Lock()
	call.turns = append(call.turns, map[string]string{
		"role": role,
		"at":   time.Now().UTC().Format(time.RFC3339),
		"text": text,
	})
	call.mu.Unlock()
}

func (o *Outbound) finishTalk(id, reason string) {
	call := o.takeTalk(id)
	if call == nil {
		return
	}
	o.markEnding(id)
	if (reason == "caller_hangup" || reason == "remote_hangup") && !o.NoGrace {
		timer := time.NewTimer(transcriptGrace)
		select {
		case <-call.ctx.Done():
			if !timer.Stop() {
				<-timer.C
			}
		case <-timer.C:
		}
	}
	call.cancel()
	select {
	case <-call.ready:
	case <-time.After(time.Second):
	}
	if call.voice != nil {
		_ = call.voice.Close()
		if call.modelUp && call.metrics != nil {
			call.metrics.ModelSessions.Add(-1)
		}
	}
	if call.channelID != "" && o.ARI != nil {
		_, _, _ = o.ARI.do(context.Background(), http.MethodDelete, "/channels/"+url.PathEscape(call.channelID), nil)
	}
	if call.bridgeID != "" && o.ARI != nil {
		_, _, _ = o.ARI.do(context.Background(), http.MethodDelete, "/bridges/"+url.PathEscape(call.bridgeID), nil)
	}
	if reason == "caller_hangup" || reason == "remote_hangup" {
		call.mu.Lock()
		acked := call.outcomeAcked
		sample := publicTurns(call.turns)
		call.mu.Unlock()
		if !acked && len(sample) > 0 {
			outcome, details, ok := o.infer(call.purpose, sample)
			if ok {
				if canonical := canonicalOutcome(outcome); canonical != "" {
					call.mu.Lock()
					call.outcome = canonical
					if strings.TrimSpace(details) != "" {
						call.details = strings.TrimSpace(details)
					}
					call.inferred = true
					call.mu.Unlock()
				}
			}
		}
	}
	call.mu.Lock()
	call.normalizeOutcome()
	outcome := call.outcome
	details := call.details
	inferred := call.inferred
	turns := publicTurns(call.turns)
	open := append([]string(nil), call.requests...)
	pending := append([]map[string]string(nil), call.pending...)
	call.mu.Unlock()
	o.Registry.SetResult(id, outcome, details, inferred, turns, pending)
	finished, ok := o.Registry.Finish(id, reason)
	if !ok {
		return
	}
	name := "call.ended"
	switch reason {
	case "originate_failed", "model_unavailable", "answer_failed", "media_failed", "media_timeout":
		name = "call.failed"
	}
	summary := details
	if summary == "" {
		summary = call.purpose
	}
	o.emit(name, id, call.to, int(time.Since(finished.Started).Seconds()), reason, summary, turns, &eventExtra{
		outcome: outcome,
		details: map[string]any{"text": details, "inferred": inferred},
		open:    open,
		pending: pending,
	})
}

func (o *Outbound) hasTalk(id string) bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.talks != nil && o.talks[id] != nil
}

func (o *Outbound) getTalk(id string) *talk {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.talks == nil {
		return nil
	}
	return o.talks[id]
}

func publicTurns(turns []map[string]string) []map[string]string {
	out := make([]map[string]string, 0, len(turns))
	for _, turn := range turns {
		out = append(out, map[string]string{
			"role": turn["role"],
			"at":   turn["at"],
			"text": turn["text"],
		})
	}
	return out
}

func (o *Outbound) infer(purpose string, turns []map[string]string) (string, string, bool) {
	if o != nil && o.Infer != nil {
		return o.Infer(purpose, turns)
	}
	if o == nil {
		return "", "", false
	}
	return inferOutcomeHTTP(o.Config, purpose, turns)
}

func (o *Outbound) markEnding(id string) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.ending == nil {
		o.ending = map[string]struct{}{}
	}
	o.ending[id] = struct{}{}
}

func (o *Outbound) isEnding(id string) bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	_, ok := o.ending[id]
	return ok
}

func (o *Outbound) takeTalk(id string) *talk {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.talks == nil {
		return nil
	}
	call := o.talks[id]
	delete(o.talks, id)
	return call
}

func (o *Outbound) talkForChannel(channelID string) string {
	if channelID == "" {
		return ""
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	for id, call := range o.talks {
		if call.channelID == channelID {
			return id
		}
	}
	return ""
}

func (o *Outbound) metrics() *Metrics {
	if o.Events != nil {
		return o.Events.Metrics
	}
	return nil
}

func (o *Outbound) commandTalk(op string, args map[string]any) error {
	id := stringArg(args, "call_id")
	switch op {
	case "hangup":
		if o.hasTalk(id) {
			o.finishTalk(id, "remote_hangup")
			return nil
		}
		if _, ok := o.Registry.Get(id); !ok {
			return errors.New("not_found")
		}
		o.hangup(id, "remote_hangup")
		return nil
	case "say", "inject":
		text := strings.TrimSpace(stringArg(args, "text"))
		if text == "" {
			return errors.New("text_required")
		}
		call := o.getTalk(id)
		if call == nil {
			return errors.New("not_found")
		}
		call.Inject(text, op == "say")
		return nil
	default:
		return errors.New("unsupported")
	}
}

func (o *Outbound) rememberRequest(id, request, via string) bool {
	requestID := newEventID()
	item := map[string]string{
		"request_id":  requestID,
		"request":     request,
		"deliver_via": via,
	}
	var number string
	if call := o.getTalk(id); call != nil {
		number = call.to
		call.mu.Lock()
		call.requests = append(call.requests, requestID)
		call.pending = append(call.pending, item)
		call.mu.Unlock()
	}
	if o.Registry != nil {
		o.Registry.AddPending(id, item)
	}
	if o.Events == nil {
		return false
	}
	payload := map[string]any{
		"type":          "event",
		"eventId":       newEventID(),
		"name":          "call.request",
		"callId":        id,
		"requestId":     requestID,
		"direction":     "outbound",
		"to":            number,
		"request":       request,
		"deliverVia":    via,
		"callStillLive": true,
		"sentAt":        time.Now().UTC().Format(time.RFC3339),
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return false
	}
	o.Events.Enqueue(payload["eventId"].(string), raw)
	return o.Events.Connected()
}

func forceMessage(text string) map[string]any {
	return map[string]any{
		"type": "conversation.item.create",
		"item": map[string]any{
			"type":    "force_message",
			"role":    "assistant",
			"content": []any{map[string]any{"type": "output_text", "text": text}},
		},
	}
}

func userText(text string) map[string]any {
	return map[string]any{
		"type": "conversation.item.create",
		"item": map[string]any{
			"type":    "message",
			"role":    "user",
			"content": []any{map[string]any{"type": "input_text", "text": text}},
		},
	}
}

func functionOutput(callID, output string) map[string]any {
	return map[string]any{
		"type": "conversation.item.create",
		"item": map[string]any{
			"type":    "function_call_output",
			"call_id": callID,
			"output":  output,
		},
	}
}

func truncateItem(itemID string, ms int) map[string]any {
	if ms < 0 {
		ms = 0
	}
	return map[string]any{
		"type":          "conversation.item.truncate",
		"item_id":       itemID,
		"content_index": 0,
		"audio_end_ms":  ms,
	}
}

func argMap(raw any) map[string]any {
	switch value := raw.(type) {
	case string:
		var parsed map[string]any
		if json.Unmarshal([]byte(value), &parsed) == nil {
			return parsed
		}
	case map[string]any:
		return value
	}
	return map[string]any{}
}

func nestedArgs(raw any) map[string]any {
	if value, ok := raw.(map[string]any); ok {
		return value
	}
	return map[string]any{}
}

func stringField(event map[string]any, key string) string {
	value, _ := event[key].(string)
	return value
}

func firstText(event map[string]any, keys ...string) string {
	for _, key := range keys {
		if value := stringField(event, key); value != "" {
			return value
		}
	}
	return ""
}
