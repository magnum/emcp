package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestAPIHealthMetricsAndCalls(t *testing.T) {
	token := strings.Repeat("b", 32)
	reg := NewRegistry()
	reg.Up(Call{ID: "c-" + strings.Repeat("a", 32), Direction: "inbound", From: "+390000000000", To: "777", Started: time.Now().UTC().Add(-2 * time.Second)})
	metrics := NewMetrics()
	for n := 1; n <= 100; n++ {
		metrics.ObserveTurn(float64(n))
	}
	api := &API{Config: Config{BridgeToken: token, Echo: true}, Registry: reg, Metrics: metrics}
	server := httptest.NewServer(api.Handler())
	defer server.Close()

	health := getJSON(t, server.URL+"/healthz", "")
	if health["ok"] != true || health["echo"] != true || health["ari"] != "disabled" {
		t.Fatalf("%v", health)
	}
	body := getRaw(t, server.URL+"/metrics", "")
	if !strings.Contains(body, `turn_latency_ms{quantile="0.5"} 50`) || !strings.Contains(body, `turn_latency_ms{quantile="0.95"} 95`) {
		t.Fatal(body)
	}
	req, err := http.NewRequest(http.MethodGet, server.URL+"/calls?active=1", nil)
	if err != nil {
		t.Fatal(err)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("status %d", res.StatusCode)
	}
	listed := getJSON(t, server.URL+"/calls?active=1&limit=10", token)
	calls, _ := listed["calls"].([]any)
	if len(calls) != 1 {
		t.Fatalf("%v", listed)
	}
}

func getJSON(t *testing.T, url, token string) map[string]any {
	t.Helper()
	var parsed map[string]any
	if err := json.Unmarshal([]byte(getRaw(t, url, token)), &parsed); err != nil {
		t.Fatal(err)
	}
	return parsed
}

func getRaw(t *testing.T, url, token string) string {
	t.Helper()
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("X-Bridge-Token", token)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("%s %d", url, res.StatusCode)
	}
	buf := make([]byte, 1<<16)
	n, _ := res.Body.Read(buf)
	return string(buf[:n])
}
