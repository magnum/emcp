package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"sync"
)

var errUnavailable = errors.New("fasttools_unavailable")

// MCP is a warm client for the emcp context "voce". The session id from
// initialize is reused. A 404 retries initialize once, then fails the tool
// without failing the phone call.
type MCP struct {
	URL    string
	Key    string
	HTTP   *http.Client
	mu     sync.Mutex
	sid    string
	nextID int
}

func NewMCP(url, key string) *MCP {
	return &MCP{URL: url, Key: key, HTTP: &http.Client{}}
}

func (m *MCP) Warm(ctx context.Context) error {
	if m == nil || m.URL == "" {
		return errUnavailable
	}
	return m.initialize(ctx)
}

// Refresh reads the tool catalog. It does nothing while a call is active.
func (m *MCP) Refresh(ctx context.Context, active int) error {
	if active > 0 || m == nil || m.URL == "" {
		return nil
	}
	_, err := m.rpc(ctx, "tools/call", map[string]any{
		"name":      "context_list_tools",
		"arguments": map[string]any{"server": "googleworkspace"},
	}, false)
	return err
}

func (m *MCP) Call(ctx context.Context, server, tool string, args map[string]any) (map[string]any, error) {
	if m == nil || m.URL == "" {
		return nil, errUnavailable
	}
	m.mu.Lock()
	sid := m.sid
	m.mu.Unlock()
	if sid == "" {
		if err := m.initialize(ctx); err != nil {
			return nil, err
		}
	}
	raw, err := m.rpc(ctx, "tools/call", map[string]any{
		"name": "context_call_tool",
		"arguments": map[string]any{
			"server":    server,
			"tool":      tool,
			"arguments": args,
		},
	}, false)
	if err != nil {
		return nil, err
	}
	return toolResult(raw), nil
}

func (m *MCP) initialize(ctx context.Context) error {
	_, err := m.rpc(ctx, "initialize", map[string]any{
		"protocolVersion": "2025-03-26",
		"capabilities":    map[string]any{},
		"clientInfo":      map[string]any{"name": "emcp-voip-bridge", "version": bridgeVersion},
	}, true)
	if err != nil {
		return err
	}
	_, _ = m.rpc(ctx, "notifications/initialized", map[string]any{}, true)
	return nil
}

func (m *MCP) rpc(ctx context.Context, method string, params any, initializing bool) (json.RawMessage, error) {
	m.mu.Lock()
	m.nextID++
	id := m.nextID
	sid := m.sid
	m.mu.Unlock()
	payload := map[string]any{"jsonrpc": "2.0", "method": method, "params": params}
	if method != "notifications/initialized" {
		payload["id"] = id
	}
	status, header, body, err := m.post(ctx, payload, sid)
	if err != nil {
		return nil, errUnavailable
	}
	if status == http.StatusNotFound && !initializing {
		m.mu.Lock()
		m.sid = ""
		m.mu.Unlock()
		if err := m.initialize(ctx); err != nil {
			return nil, errUnavailable
		}
		return m.rpc(ctx, method, params, true)
	}
	if status >= 400 && status != http.StatusAccepted {
		return nil, errUnavailable
	}
	if header != nil {
		if got := header.Get("Mcp-Session-Id"); got != "" {
			m.mu.Lock()
			m.sid = got
			m.mu.Unlock()
		}
	}
	if method == "notifications/initialized" || len(body) == 0 {
		return nil, nil
	}
	var envelope struct {
		Error  *struct{ Message string } `json:"error"`
		Result json.RawMessage           `json:"result"`
	}
	if json.Unmarshal(body, &envelope) != nil {
		return nil, errUnavailable
	}
	if envelope.Error != nil {
		return nil, errUnavailable
	}
	return envelope.Result, nil
}

func (m *MCP) post(ctx context.Context, payload any, sid string) (int, http.Header, []byte, error) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return 0, nil, nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, m.URL, bytes.NewReader(raw))
	if err != nil {
		return 0, nil, nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	if sid != "" {
		req.Header.Set("Mcp-Session-Id", sid)
	}
	if m.Key != "" {
		req.Header.Set("Authorization", "Bearer "+m.Key)
	}
	client := m.HTTP
	if client == nil {
		client = http.DefaultClient
	}
	res, err := client.Do(req)
	if err != nil {
		return 0, nil, nil, err
	}
	defer res.Body.Close()
	body, err := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if err != nil {
		return res.StatusCode, res.Header, nil, err
	}
	return res.StatusCode, res.Header, body, nil
}

func toolResult(raw json.RawMessage) map[string]any {
	if len(raw) == 0 {
		return map[string]any{}
	}
	var direct map[string]any
	if json.Unmarshal(raw, &direct) == nil {
		if content, ok := direct["content"].([]any); ok && len(content) > 0 {
			if first, ok := content[0].(map[string]any); ok {
				if text, ok := first["text"].(string); ok {
					var parsed map[string]any
					if json.Unmarshal([]byte(text), &parsed) == nil {
						return parsed
					}
					return map[string]any{"text": text}
				}
			}
		}
		return direct
	}
	return map[string]any{}
}
