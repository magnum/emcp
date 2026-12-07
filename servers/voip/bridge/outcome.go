package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"strings"
	"time"
)

// transcriptGrace is how long a caller hangup keeps the realtime socket open
// so a transcription.completed already on the wire is still recorded.
const transcriptGrace = 400 * time.Millisecond

// OutcomeInfer classifies a finished call from its transcript. ok is false
// when the model cannot be asked or the answer is not a known outcome.
type OutcomeInfer func(purpose string, turns []map[string]string) (outcome, details string, ok bool)

const (
	xaiChatURL    = "https://api.x.ai/v1/chat/completions"
	openaiChatURL = "https://api.openai.com/v1/chat/completions"
	inferSystem   = "Classifichi l'esito di una telefonata già finita. Rispondi solo con un oggetto JSON con le chiavi outcome e details. outcome è uno di agreed, declined, pending, failed. pending se la controparte ha proposto un'alternativa non autorizzata. details riporta data, ora, persone, nome e proposte, e resta vuoto se non risultano. Non inventare dati assenti."
)

func inferOutcomeHTTP(cfg Config, purpose string, turns []map[string]string) (string, string, bool) {
	endpoint, key, model := chatTarget(cfg)
	if endpoint == "" || key == "" {
		return "", "", false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	return inferChat(ctx, endpoint, key, model, purpose, turns)
}

func chatTarget(cfg Config) (endpoint, key, model string) {
	if cfg.ModelProvider != "openai" && cfg.XAIKey != "" {
		model = cfg.XAITextModel
		if model == "" {
			model = "grok-4.7"
		}
		return xaiChatURL, cfg.XAIKey, model
	}
	if cfg.OpenAIKey != "" {
		model = cfg.OpenAITextModel
		if model == "" {
			model = "gpt-4o-mini"
		}
		return openaiChatURL, cfg.OpenAIKey, model
	}
	if cfg.XAIKey != "" {
		model = cfg.XAITextModel
		if model == "" {
			model = "grok-4.7"
		}
		return xaiChatURL, cfg.XAIKey, model
	}
	return "", "", ""
}

// inferChat posts to the documented chat completions endpoint
// (https://api.x.ai/v1/chat/completions, OpenAI-compatible): model and messages.
func inferChat(ctx context.Context, endpoint, key, model, purpose string, turns []map[string]string) (string, string, bool) {
	payload := map[string]any{
		"model": model,
		"messages": []map[string]string{
			{"role": "system", "content": inferSystem},
			{"role": "user", "content": inferUser(purpose, turns)},
		},
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", "", false
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(raw))
	if err != nil {
		return "", "", false
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Content-Type", "application/json")
	client := &http.Client{Timeout: 8 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		log.Print("outcome inference failed")
		return "", "", false
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
	if err != nil || resp.StatusCode >= 300 {
		log.Print("outcome inference failed")
		return "", "", false
	}
	return parseInference(body)
}

func inferUser(purpose string, turns []map[string]string) string {
	var b strings.Builder
	b.WriteString("Scopo: ")
	b.WriteString(strings.TrimSpace(purpose))
	b.WriteString("\nTrascrizione:\n")
	for _, turn := range turns {
		b.WriteString(turn["role"])
		b.WriteString(": ")
		b.WriteString(turn["text"])
		b.WriteString("\n")
	}
	return b.String()
}

func parseInference(raw []byte) (string, string, bool) {
	var envelope struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
	}
	if json.Unmarshal(raw, &envelope) != nil || len(envelope.Choices) == 0 {
		return "", "", false
	}
	content := strings.TrimSpace(envelope.Choices[0].Message.Content)
	content = strings.TrimPrefix(content, "```json")
	content = strings.TrimPrefix(content, "```")
	content = strings.TrimSuffix(content, "```")
	content = strings.TrimSpace(content)
	var parsed struct {
		Outcome string `json:"outcome"`
		Details string `json:"details"`
	}
	if json.Unmarshal([]byte(content), &parsed) != nil {
		return "", "", false
	}
	outcome := canonicalOutcome(parsed.Outcome)
	if outcome == "" {
		return "", "", false
	}
	return outcome, strings.TrimSpace(parsed.Details), true
}
