package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// Outbound places an announce call or a realtime conversation. The ack is sent
// by the caller before Begin, so the dial itself is not on the tool's wait.
type Outbound struct {
	Config    Config
	ARI       *ARI
	Registry  *Registry
	Events    *Control
	Speak     func(text string) (media string, cleanup func(), err error)
	DialVoice VoiceDial
	Hub       *MediaHub
	Fast      *Fast
	// Infer classifies a transcript after the other party hangs up. Tests set it.
	// Production leaves it nil and uses the text chat endpoint.
	Infer   OutcomeInfer
	NoGrace bool

	mu      sync.Mutex
	pending map[string]*announceCall
	talks   map[string]*talk
	ending  map[string]struct{}
	daily   map[string]int
}

type announceCall struct {
	to         string
	text       string
	purpose    string
	seconds    int
	media      string
	cleanup    func()
	playbackID string
	channelID  string
}

func (o *Outbound) Prepare(args map[string]any) (map[string]any, error) {
	mode := stringArg(args, "mode")
	if mode == "" {
		mode = "conversation"
	}
	switch mode {
	case "announce":
		return o.prepareAnnounce(args)
	case "conversation":
		return o.prepareConversation(args)
	default:
		return nil, errors.New("mode_unsupported")
	}
}

func (o *Outbound) prepareAnnounce(args map[string]any) (map[string]any, error) {
	text := strings.TrimSpace(stringArg(args, "announce_text"))
	if text == "" || len([]rune(text)) > 1000 {
		return nil, errors.New("announce_required")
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
	if o.Speak == nil && !o.ttsReady() {
		return nil, errors.New("tts_unavailable")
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
	seconds := intArg(args, "max_seconds")
	if seconds < 30 || seconds > 900 {
		seconds = policy.MaxCallSeconds
	}
	if policy.MaxCallSeconds > 0 && seconds > policy.MaxCallSeconds {
		seconds = policy.MaxCallSeconds
	}
	if seconds <= 0 {
		seconds = 60
	}
	o.Registry.Up(Call{ID: id, Direction: "outbound", To: number, State: "dialing"})
	o.mu.Lock()
	if o.pending == nil {
		o.pending = map[string]*announceCall{}
	}
	o.pending[id] = &announceCall{to: number, text: text, purpose: strings.TrimSpace(stringArg(args, "purpose")), seconds: seconds}
	o.mu.Unlock()
	return map[string]any{"call_id": id, "status": "dialing"}, nil
}

func (o *Outbound) Begin(callID string) {
	if o.hasTalk(callID) {
		go o.runTalk(callID)
		return
	}
	go o.run(callID)
}

func (o *Outbound) run(callID string) {
	call := o.takePending(callID)
	if call == nil {
		return
	}
	media, cleanup, err := o.speak(call.text)
	if err != nil {
		o.fail(callID, "tts_failed")
		return
	}
	o.mu.Lock()
	if current := o.pending[callID]; current != nil {
		current.media = media
		current.cleanup = cleanup
	}
	o.mu.Unlock()
	channelID, err := o.originate(callID, call.to)
	if err != nil {
		o.fail(callID, "originate_failed")
		return
	}
	o.mu.Lock()
	if current := o.pending[callID]; current != nil {
		current.channelID = channelID
	}
	o.mu.Unlock()
	o.Registry.BindChannel(callID, channelID, false)
	o.emit("call.started", callID, call.to, 0, "", call.purpose, nil, nil)
	time.AfterFunc(time.Duration(call.seconds)*time.Second, func() {
		o.hangup(callID, "max_seconds")
	})
}

// HandleStasis plays the announcement once the far end is in the app.
// It returns true when the event belongs to an outbound announce call.
func (o *Outbound) HandleStasis(ctx context.Context, event stasisEvent) bool {
	if len(event.Args) < 1 || event.Args[0] != "outbound" {
		return false
	}
	if len(event.Args) < 2 {
		return true
	}
	callID := event.Args[1]
	if o.hasTalk(callID) {
		o.answerTalk(ctx, callID, event)
		return true
	}
	o.mu.Lock()
	call := o.pending[callID]
	media := ""
	if call != nil {
		media = call.media
		call.channelID = event.Channel.ID
	}
	o.mu.Unlock()
	if call == nil {
		return true
	}
	o.Registry.BindChannel(callID, event.Channel.ID, true)
	if _, status, err := o.ARI.do(ctx, http.MethodPost, "/channels/"+url.PathEscape(event.Channel.ID)+"/answer", nil); err != nil || (status >= 400 && status != http.StatusConflict) {
		o.fail(callID, "answer_failed")
		return true
	}
	if media == "" {
		o.fail(callID, "tts_failed")
		return true
	}
	path := "/channels/" + url.PathEscape(event.Channel.ID) + "/play?media=" + url.QueryEscape(media)
	body, status, err := o.ARI.do(ctx, http.MethodPost, path, nil)
	if err != nil || status >= 400 {
		o.fail(callID, "play_failed")
		return true
	}
	var playback struct {
		ID string `json:"id"`
	}
	_ = json.Unmarshal(body, &playback)
	if playback.ID != "" {
		o.mu.Lock()
		if current := o.pending[callID]; current != nil {
			current.playbackID = playback.ID
		}
		o.mu.Unlock()
	}
	return true
}

func (o *Outbound) HandlePlayback(ctx context.Context, playbackID string) bool {
	callID := o.callByPlayback(playbackID)
	if callID == "" {
		return false
	}
	o.hangup(callID, "announce_done")
	_ = ctx
	return true
}

func (o *Outbound) HandleGone(channelID string) bool {
	if id := o.talkForChannel(channelID); id != "" {
		o.finishTalk(id, "caller_hangup")
		return true
	}
	if id, ok := o.Registry.CallIDForChannel(channelID); ok && o.hasTalk(id) {
		o.finishTalk(id, "caller_hangup")
		return true
	}
	callID, known := o.Registry.CallIDForChannel(channelID)
	if !known {
		callID = o.callByChannel(channelID)
		known = callID != ""
	}
	if !known || o.isEnding(callID) {
		return known
	}
	record, exists := o.Registry.Get(callID)
	if !exists || record.Direction != "outbound" {
		return false
	}
	finished, ok := o.Registry.Finish(callID, "caller_hangup")
	if !ok {
		return true
	}
	pending := o.forget(callID)
	if pending != nil && pending.cleanup != nil {
		pending.cleanup()
	}
	to := finished.To
	purpose := ""
	var turns []map[string]string
	if pending != nil {
		if pending.to != "" {
			to = pending.to
		}
		purpose = pending.purpose
		if pending.text != "" {
			turns = []map[string]string{{"role": "agent", "at": time.Now().UTC().Format(time.RFC3339), "text": pending.text}}
		}
	}
	o.emit("call.ended", callID, to, int(time.Since(finished.Started).Seconds()), "caller_hangup", purpose, turns, nil)
	return true
}

func (o *Outbound) originate(callID, number string) (string, error) {
	template := o.Config.OutboundEndpoint
	if template == "" {
		template = "PJSIP/{number}@trunk-uscita"
	}
	endpoint := strings.ReplaceAll(template, "{number}", strings.TrimPrefix(number, "+"))
	query := url.Values{}
	query.Set("endpoint", endpoint)
	query.Set("app", o.Config.ARIApp)
	query.Set("appArgs", "outbound,"+callID)
	query.Set("timeout", "30")
	body, status, err := o.ARI.do(context.Background(), http.MethodPost, "/channels?"+query.Encode(), nil)
	if err != nil {
		return "", err
	}
	if status >= 400 {
		return "", fmt.Errorf("ari originate status %d", status)
	}
	var parsed struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil || parsed.ID == "" {
		return "", errors.New("ari originate missing channel")
	}
	return parsed.ID, nil
}

func (o *Outbound) hangup(callID, reason string) {
	call, ok := o.Registry.Finish(callID, reason)
	if !ok {
		return
	}
	pending := o.forget(callID)
	if pending != nil && pending.channelID != "" && o.ARI != nil {
		_, _, _ = o.ARI.do(context.Background(), http.MethodDelete, "/channels/"+url.PathEscape(pending.channelID), nil)
	}
	if pending != nil && pending.cleanup != nil {
		pending.cleanup()
	}
	name := "call.ended"
	if reason == "originate_failed" || reason == "tts_failed" || reason == "answer_failed" || reason == "play_failed" {
		name = "call.failed"
	}
	turns := []map[string]string{}
	if pending != nil && pending.text != "" {
		turns = []map[string]string{{"role": "agent", "at": time.Now().UTC().Format(time.RFC3339), "text": pending.text}}
	}
	purpose := ""
	to := call.To
	if pending != nil {
		purpose = pending.purpose
		if pending.to != "" {
			to = pending.to
		}
	}
	o.emit(name, callID, to, int(time.Since(call.Started).Seconds()), reason, purpose, turns, nil)
}

func (o *Outbound) fail(callID, reason string) {
	o.hangup(callID, reason)
}

type eventExtra struct {
	outcome string
	details map[string]any
	open    []string
	pending []map[string]string
}

func (o *Outbound) emit(name, callID, to string, duration int, reason, purpose string, turns []map[string]string, extra *eventExtra) {
	if o.Events == nil {
		return
	}
	payload := map[string]any{
		"type":      "event",
		"eventId":   newEventID(),
		"name":      name,
		"callId":    callID,
		"direction": "outbound",
		"to":        to,
		"durationS": duration,
		"sentAt":    time.Now().UTC().Format(time.RFC3339),
	}
	if reason != "" {
		payload["endReason"] = reason
	}
	if purpose != "" {
		payload["summary"] = purpose
	}
	if name == "call.ended" || name == "call.failed" {
		if turns == nil {
			turns = []map[string]string{}
		}
		payload["turns"] = turns
	} else if len(turns) > 0 {
		payload["turns"] = turns
	}
	if extra != nil {
		payload["outcome"] = extra.outcome
		if extra.details != nil {
			payload["details"] = extra.details
		}
		if len(extra.open) > 0 {
			payload["openRequests"] = extra.open
		}
		if len(extra.pending) > 0 {
			payload["pending_requests"] = extra.pending
		}
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return
	}
	o.Events.Enqueue(payload["eventId"].(string), raw)
	if name == "call.ended" || name == "call.failed" {
		outcome := ""
		if extra != nil {
			outcome = extra.outcome
		}
		chars := 0
		for _, turn := range turns {
			chars += utf8.RuneCountInString(turn["text"])
		}
		log.Printf("%s sent call_id=%s outcome=%s end_reason=%s transcript_chars=%d", name, callID, outcome, reason, chars)
	}
}

func (o *Outbound) policy() (cachedPolicy, error) {
	if o.Events == nil {
		return cachedPolicy{}, errors.New("policy_unavailable")
	}
	raw := o.Events.LastPolicy()
	if len(raw) == 0 {
		return cachedPolicy{}, errors.New("policy_unavailable")
	}
	var policy cachedPolicy
	if err := json.Unmarshal(raw, &policy); err != nil {
		return cachedPolicy{}, errors.New("policy_unavailable")
	}
	return policy, nil
}

type cachedPolicy struct {
	DestAllowlist  []string `json:"destAllowlist"`
	MaxCallSeconds int      `json:"maxCallSeconds"`
	MaxCallsPerDay int      `json:"maxCallsPerDay"`
	MaxConcurrent  int      `json:"maxConcurrent"`
}

func (o *Outbound) reserveDay(limit int) error {
	if limit < 1 {
		limit = 20
	}
	day := time.Now().In(romeLocation()).Format("2006-01-02")
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.daily == nil {
		o.daily = map[string]int{}
	}
	if o.daily[day] >= limit {
		return errors.New("max_calls_per_day")
	}
	o.daily[day]++
	return nil
}

func (o *Outbound) releaseDay() {
	day := time.Now().In(romeLocation()).Format("2006-01-02")
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.daily == nil || o.daily[day] == 0 {
		return
	}
	o.daily[day]--
}

func (o *Outbound) ttsReady() bool {
	if _, err := exec.LookPath("espeak-ng"); err != nil {
		return false
	}
	info, err := os.Stat(o.soundsDir())
	return err == nil && info.IsDir()
}

func (o *Outbound) speak(text string) (string, func(), error) {
	if o.Speak != nil {
		return o.Speak(text)
	}
	return synthesizeItalian(text, o.soundsDir(), o.Config.AnnounceVoice)
}

func (o *Outbound) soundsDir() string {
	if o.Config.SoundsDir != "" {
		return o.Config.SoundsDir
	}
	return "/asterisk-sounds"
}

func (o *Outbound) takePending(id string) *announceCall {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.pending[id]
}

func (o *Outbound) forget(id string) *announceCall {
	o.mu.Lock()
	defer o.mu.Unlock()
	call := o.pending[id]
	delete(o.pending, id)
	return call
}

func (o *Outbound) callByPlayback(id string) string {
	o.mu.Lock()
	defer o.mu.Unlock()
	for callID, call := range o.pending {
		if call.playbackID == id {
			return callID
		}
	}
	return ""
}

func (o *Outbound) callByChannel(id string) string {
	o.mu.Lock()
	defer o.mu.Unlock()
	for callID, call := range o.pending {
		if call.channelID == id {
			return callID
		}
	}
	if found, ok := o.Registry.CallIDForChannel(id); ok {
		if _, exists := o.pending[found]; exists {
			return found
		}
	}
	return ""
}

func synthesizeItalian(text, dir, voice string) (string, func(), error) {
	if voice == "" {
		voice = "it"
	}
	name := "emcp-" + newEventID()
	path := filepath.Join(dir, name+".wav")
	raw := filepath.Join(dir, name+"-src.wav")
	cmd := exec.Command("espeak-ng", "-v", voice, "-s", "150", "-w", raw, "--", text)
	if err := cmd.Run(); err != nil {
		return "", nil, err
	}
	defer os.Remove(raw)
	pcm, rate, err := readPCM(raw)
	if err != nil {
		return "", nil, err
	}
	if err := writeTelephonyWav(path, downsampleTo8k(pcm, rate)); err != nil {
		return "", nil, err
	}
	cleanup := func() { _ = os.Remove(path) }
	return "sound:custom/" + name, cleanup, nil
}

func readPCM(path string) ([]byte, int, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, 0, err
	}
	if len(raw) < 44 || string(raw[0:4]) != "RIFF" {
		return nil, 0, errors.New("wav")
	}
	rate := int(binaryUint32(raw[24:28]))
	data := raw[44:]
	for i := 12; i+8 <= len(raw); {
		id := string(raw[i : i+4])
		size := int(binaryUint32(raw[i+4 : i+8]))
		start := i + 8
		if id == "data" && start+size <= len(raw) {
			data = raw[start : start+size]
			break
		}
		i = start + size
	}
	return data, rate, nil
}

func binaryUint32(b []byte) uint32 {
	return uint32(b[0]) | uint32(b[1])<<8 | uint32(b[2])<<16 | uint32(b[3])<<24
}

func newCallID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return "c-" + hex.EncodeToString(raw[:]), nil
}

func newEventID() string {
	var raw [8]byte
	_, _ = rand.Read(raw[:])
	return "evt-" + hex.EncodeToString(raw[:])
}

func stringArg(args map[string]any, key string) string {
	value, _ := args[key].(string)
	return value
}

func intArg(args map[string]any, key string) int {
	switch value := args[key].(type) {
	case float64:
		return int(value)
	case int:
		return value
	default:
		return 0
	}
}

func romeLocation() *time.Location {
	loc, err := time.LoadLocation("Europe/Rome")
	if err != nil {
		return time.FixedZone("CET", 3600)
	}
	return loc
}
