package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestMCPRetriesAStaleSessionAndSkipsRefreshDuringACall(t *testing.T) {
	key := "fast-test-key"
	var mu sync.Mutex
	var bodies []string
	var auth []string
	n := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		mu.Lock()
		n++
		step := n
		bodies = append(bodies, string(raw))
		auth = append(auth, r.Header.Get("Authorization"))
		mu.Unlock()
		switch step {
		case 1, 4:
			w.Header().Set("Mcp-Session-Id", "sess")
			_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-03-26"}}`)
		case 2, 5:
			w.WriteHeader(http.StatusAccepted)
		case 3:
			w.WriteHeader(http.StatusNotFound)
		default:
			_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"{\"when\":\"domani\"}"}]}}`)
		}
	}))
	defer server.Close()
	mcp := NewMCP(server.URL, key)
	if err := mcp.Refresh(context.Background(), 1); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	if n != 0 {
		t.Fatal("refresh ran during a call")
	}
	mu.Unlock()
	result, err := mcp.Call(context.Background(), "googleworkspace", "list_events", map[string]any{"day": "domani"})
	if err != nil || result["when"] != "domani" {
		t.Fatalf("%v %v", result, err)
	}
	mu.Lock()
	defer mu.Unlock()
	for _, header := range auth {
		if header != "Bearer "+key {
			t.Fatal("authorization")
		}
	}
	joined := strings.Join(bodies, "\n")
	if strings.Contains(joined, key) {
		t.Fatal("key leaked into the body")
	}
	if !strings.Contains(joined, "context_call_tool") || !strings.Contains(joined, "initialize") {
		t.Fatal(joined)
	}
}

func TestPolicySyncDropsTheToolCache(t *testing.T) {
	calls := 0
	fast := &Fast{
		Timeout: time.Second,
		TTL:     time.Second,
		Run: func(context.Context, string, string, map[string]any) (map[string]any, error) {
			calls++
			return map[string]any{"ok": true}, nil
		},
	}
	ctx := context.Background()
	if _, err := fast.Call(ctx, "googleworkspace", "list_events", map[string]any{}); err != nil {
		t.Fatal(err)
	}
	if _, err := fast.Call(ctx, "googleworkspace", "list_events", map[string]any{}); err != nil || calls != 1 {
		t.Fatal(calls, err)
	}
	control := NewControl(Config{}, NewRegistry(), NewMetrics())
	control.Fast = fast
	control.handle(ctx, nil, map[string]any{"type": "policy_sync", "destAllowlist": []any{}})
	if _, err := fast.Call(ctx, "googleworkspace", "list_events", map[string]any{}); err != nil || calls != 2 {
		t.Fatal(calls, err)
	}
}
