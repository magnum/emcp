package main

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"math"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// Voice is one realtime session. PCM on this side is always 16 kHz mono
// little-endian, which is the AudioSocket slin16 frame.
type Voice interface {
	Provider() string
	Send(ctx context.Context, payload any) error
	WritePCM(ctx context.Context, pcm []byte) error
	Read(ctx context.Context) (VoiceMsg, error)
	Close() error
}

type VoiceMsg struct {
	JSON map[string]any
	PCM  []byte
}

type VoiceDial func(ctx context.Context, cfg Config, instructions string) (Voice, error)

func dialVoice(ctx context.Context, cfg Config, instructions string) (Voice, error) {
	var first error
	if cfg.XAIKey != "" && cfg.ModelProvider != "openai" {
		voice, err := dialXAI(ctx, cfg, instructions)
		if err == nil {
			return voice, nil
		}
		first = err
	}
	if cfg.OpenAIKey != "" {
		return dialOpenAI(ctx, cfg, instructions)
	}
	if first != nil {
		return nil, first
	}
	return nil, errors.New("model_unconfigured")
}

func dialXAI(ctx context.Context, cfg Config, instructions string) (Voice, error) {
	if cfg.XAIKey == "" {
		return nil, errors.New("model_unconfigured")
	}
	model := cfg.XAIModel
	if model == "" {
		model = "grok-voice-latest"
	}
	endpoint := xaiRealtimeURL + "?model=" + url.QueryEscape(model)
	return dialSession(ctx, endpoint, cfg.XAIKey, "xai", 16000, xaiSession(cfg, instructions))
}

func dialOpenAI(ctx context.Context, cfg Config, instructions string) (Voice, error) {
	if cfg.OpenAIKey == "" {
		return nil, errors.New("model_unconfigured")
	}
	model := cfg.OpenAIModel
	if model == "" {
		model = "gpt-realtime"
	}
	endpoint := openaiRealtimeURL + "?model=" + url.QueryEscape(model)
	return dialSession(ctx, endpoint, cfg.OpenAIKey, "openai", 24000, openaiSession(cfg, instructions))
}

const (
	xaiRealtimeURL    = "wss://api.x.ai/v1/realtime"
	openaiRealtimeURL = "wss://api.openai.com/v1/realtime"
)

func dialSession(ctx context.Context, endpoint, key, provider string, rate int, session any) (Voice, error) {
	voice, err := openVoice(ctx, endpoint, key, provider, rate)
	if err != nil {
		return nil, err
	}
	if err := voice.Send(ctx, session); err != nil {
		_ = voice.Close()
		return nil, err
	}
	if err := voice.waitUpdated(ctx); err != nil {
		_ = voice.Close()
		return nil, err
	}
	return voice, nil
}

func openVoice(ctx context.Context, endpoint, key, provider string, rate int) (*wsVoice, error) {
	header := http.Header{}
	header.Set("Authorization", "Bearer "+key)
	conn, _, err := websocket.Dial(ctx, endpoint, &websocket.DialOptions{HTTPHeader: header})
	if err != nil {
		return nil, redactErr(err, key)
	}
	conn.SetReadLimit(1 << 20)
	return &wsVoice{conn: conn, provider: provider, rate: rate, key: key}, nil
}

// xaiSession uses the fields documented for wss://api.x.ai/v1/realtime:
// voice, instructions, turn_detection.type, PCM rate, binary transport, tools.
// silence_duration_ms is not in that parameter table, so it is not sent.
func xaiSession(cfg Config, instructions string) map[string]any {
	voice := cfg.XAIVoice
	if voice == "" {
		voice = "eve"
	}
	return map[string]any{
		"type": "session.update",
		"session": map[string]any{
			"voice":          voice,
			"instructions":   instructions,
			"reasoning":      map[string]any{"effort": "none"},
			"turn_detection": map[string]any{"type": "server_vad"},
			"tools":          voiceTools(cfg),
			"audio": map[string]any{
				"input": map[string]any{
					"format":    map[string]any{"type": "audio/pcm", "rate": 16000},
					"transport": "binary",
					"transcription": map[string]any{
						"model":         "grok-transcribe",
						"language_hint": "it",
					},
				},
				"output": map[string]any{
					"format":    map[string]any{"type": "audio/pcm", "rate": 16000},
					"transport": "binary",
				},
			},
		},
	}
}

// openaiSession uses the GA Realtime session: type realtime, PCM at 24000 only,
// and server_vad with silence_duration_ms. Audio stays JSON, not binary.
func openaiSession(cfg Config, instructions string) map[string]any {
	voice := cfg.OpenAIVoice
	if voice == "" {
		voice = "alloy"
	}
	silence := int(cfg.VadSilence / time.Millisecond)
	if silence <= 0 {
		silence = 400
	}
	return map[string]any{
		"type": "session.update",
		"session": map[string]any{
			"type":         "realtime",
			"instructions": instructions,
			"tools":        voiceTools(cfg),
			"tool_choice":  "auto",
			"audio": map[string]any{
				"input": map[string]any{
					"format": map[string]any{"type": "audio/pcm", "rate": 24000},
					"turn_detection": map[string]any{
						"type":                "server_vad",
						"silence_duration_ms": silence,
					},
					"transcription": map[string]any{"language": "it"},
				},
				"output": map[string]any{
					"format": map[string]any{"type": "audio/pcm", "rate": 24000},
					"voice":  voice,
				},
			},
		},
	}
}

func voiceTools(cfg Config) []any {
	tools := []any{
		functionTool("fast_tool", "Legge un dato già consentito: il calendario oppure una sola entity di Home Assistant. Non invia messaggi e non modifica nulla.", map[string]any{
			"type": "object",
			"properties": map[string]any{
				"server": map[string]any{"type": "string"},
				"tool":   map[string]any{"type": "string"},
				"args":   map[string]any{"type": "object"},
			},
			"required": []any{"server", "tool"},
		}),
		functionTool("delegate_to_mario", "Obbligatorio solo per una richiesta strutturale che cambia scopo o contesto. Una domanda che si può rispondere dentro lo scopo non va delegata. Passa la proposta a Mario e conferma subito. Non aspetta il risultato: arriva dopo, su WhatsApp o con un inject.", map[string]any{
			"type": "object",
			"properties": map[string]any{
				"request":     map[string]any{"type": "string", "description": "La proposta ricevuta, con data, ora, persone e nome"},
				"deliver_via": map[string]any{"type": "string", "enum": []any{"whatsapp"}},
			},
			"required": []any{"request"},
		}),
		functionTool("set_outcome", "Obbligatorio prima di qualunque chiusura avviata da te. Registra outcome e details, poi aspetta questo ack: end_call prima della risposta non riaggancia. Un'alternativa non autorizzata è pending, mai agreed.", map[string]any{
			"type": "object",
			"properties": map[string]any{
				"outcome": map[string]any{"type": "string", "enum": []any{"agreed", "declined", "pending", "failed"}},
				"details": map[string]any{"type": "string", "description": "Data, ora, persone, nome e proposte ricevute"},
			},
			"required": []any{"outcome", "details"},
		}),
		functionTool("end_call", "Riaggancia subito dopo l'ack di set_outcome e un saluto breve. Non ripetere tutti i dettagli e non aspettare un altro giro. Non porta l'esito: quello è già in set_outcome.", map[string]any{
			"type": "object",
			"properties": map[string]any{
				"reason": map[string]any{"type": "string"},
			},
		}),
	}
	_ = cfg
	return tools
}

func functionTool(name, description string, parameters map[string]any) map[string]any {
	return map[string]any{
		"type":        "function",
		"name":        name,
		"description": description,
		"parameters":  parameters,
	}
}

type wsVoice struct {
	conn     *websocket.Conn
	provider string
	rate     int
	key      string
	mu       sync.Mutex
}

func (v *wsVoice) Provider() string { return v.provider }

func (v *wsVoice) Send(ctx context.Context, payload any) error {
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.conn.Write(ctx, websocket.MessageText, raw)
}

func (v *wsVoice) WritePCM(ctx context.Context, pcm []byte) error {
	if len(pcm) == 0 {
		return nil
	}
	if v.provider == "openai" {
		pcm = resamplePCM(pcm, 16000, v.rate)
		return v.Send(ctx, map[string]any{
			"type":  "input_audio_buffer.append",
			"audio": base64.StdEncoding.EncodeToString(pcm),
		})
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.conn.Write(ctx, websocket.MessageBinary, pcm)
}

func (v *wsVoice) Read(ctx context.Context) (VoiceMsg, error) {
	kind, data, err := v.conn.Read(ctx)
	if err != nil {
		return VoiceMsg{}, err
	}
	if kind == websocket.MessageBinary {
		return VoiceMsg{PCM: append([]byte(nil), data...)}, nil
	}
	var event map[string]any
	if json.Unmarshal(data, &event) != nil {
		return VoiceMsg{}, nil
	}
	if v.provider == "openai" {
		if pcm := v.deltaPCM(event); len(pcm) > 0 {
			return VoiceMsg{JSON: event, PCM: resamplePCM(pcm, v.rate, 16000)}, nil
		}
	}
	return VoiceMsg{JSON: event}, nil
}

func (v *wsVoice) deltaPCM(event map[string]any) []byte {
	switch event["type"] {
	case "response.output_audio.delta", "response.audio.delta":
	default:
		return nil
	}
	encoded, _ := event["delta"].(string)
	if encoded == "" {
		encoded, _ = event["audio"].(string)
	}
	if encoded == "" {
		return nil
	}
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil
	}
	return raw
}

func (v *wsVoice) waitUpdated(ctx context.Context) error {
	wait, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	for {
		msg, err := v.Read(wait)
		if err != nil {
			return redactErr(err, v.key)
		}
		if msg.JSON == nil {
			continue
		}
		switch msg.JSON["type"] {
		case "session.updated":
			return nil
		case "error":
			return redactErr(errors.New("voice session rejected"), v.key)
		}
	}
}

func (v *wsVoice) Close() error {
	if v == nil || v.conn == nil {
		return nil
	}
	return v.conn.Close(websocket.StatusNormalClosure, "")
}

func redactErr(err error, secrets ...string) error {
	if err == nil {
		return nil
	}
	text := err.Error()
	for _, secret := range secrets {
		if secret != "" && strings.Contains(text, secret) {
			return errors.New("voice session unavailable")
		}
	}
	return err
}

func resamplePCM(pcm []byte, from, to int) []byte {
	if from == to || from <= 0 || to <= 0 || len(pcm) < 2 {
		return append([]byte(nil), pcm...)
	}
	in := make([]int16, len(pcm)/2)
	for i := range in {
		in[i] = int16(binary.LittleEndian.Uint16(pcm[i*2:]))
	}
	outN := int(math.Round(float64(len(in)) * float64(to) / float64(from)))
	if outN < 1 {
		outN = 1
	}
	out := make([]int16, outN)
	last := len(in) - 1
	for i := range out {
		pos := 0.0
		if outN > 1 {
			pos = float64(i) * float64(last) / float64(outN-1)
		}
		j := int(pos)
		if j >= last {
			out[i] = in[last]
			continue
		}
		frac := pos - float64(j)
		out[i] = int16(float64(in[j])*(1-frac) + float64(in[j+1])*frac)
	}
	raw := make([]byte, len(out)*2)
	for i, sample := range out {
		binary.LittleEndian.PutUint16(raw[i*2:], uint16(sample))
	}
	return raw
}
