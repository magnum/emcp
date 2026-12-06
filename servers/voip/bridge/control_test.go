package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestBackoffDoublesUntilThirtySeconds(t *testing.T) {
	if backoffBase(0) != time.Second || backoffBase(1) != 2*time.Second || backoffBase(2) != 4*time.Second {
		t.Fatal(backoffBase(0), backoffBase(1), backoffBase(2))
	}
	if backoffBase(8) != 30*time.Second {
		t.Fatal(backoffBase(8))
	}
}

func TestLoadRejectsAPublicListener(t *testing.T) {
	t.Setenv("BRIDGE_TOKEN", strings.Repeat("b", 32))
	t.Setenv("AUDIOSOCKET_LISTEN", "0.0.0.0:9092")
	if _, err := Load(); err == nil {
		t.Fatal("expected error")
	}
}

func TestLoadDefaultsToLoopbackAndBot1(t *testing.T) {
	t.Setenv("BRIDGE_TOKEN", strings.Repeat("b", 32))
	t.Setenv("AUDIOSOCKET_LISTEN", "")
	t.Setenv("AUDIOSOCKET_ADVERTISE", "")
	t.Setenv("METRICS_LISTEN", "")
	t.Setenv("API_LISTEN", "")
	t.Setenv("ARI_USER", "")
	t.Setenv("OUTBOUND_ENDPOINT_TEMPLATE", "")
	t.Setenv("ASTERISK_SOUNDS_DIR", "")
	t.Setenv("ANNOUNCE_VOICE", "")
	cfg, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.AudioSocketListen != "127.0.0.1:9092" || cfg.AudioSocketAdvertise != "127.0.0.1:9092" || cfg.APIListen != "127.0.0.1:8443" || cfg.ARIUser != "bot1" {
		t.Fatalf("%+v", cfg)
	}
	if cfg.OutboundEndpoint != "PJSIP/{number}@trunk-uscita" || cfg.SoundsDir != "/asterisk-sounds" || cfg.AnnounceVoice != "it" {
		t.Fatalf("%+v", cfg)
	}
}

func TestHealthStaysUpWhenEmcpIsDown(t *testing.T) {
	metrics := NewMetrics()
	cfg := Config{
		EmcpWSURL:      "ws://127.0.0.1:1/bridge_ws",
		BridgeToken:    strings.Repeat("b", 32),
		WSHeartbeat:    time.Hour,
		WSReconnectMax: 30 * time.Second,
	}
	control := NewControl(cfg, NewRegistry(), metrics)
	control.unit = 15 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		control.Run(ctx)
		close(done)
	}()
	time.Sleep(40 * time.Millisecond)
	recorder := httptest.NewRecorder()
	(&API{Config: cfg, Metrics: metrics}).healthz(recorder, httptest.NewRequest(http.MethodGet, "/healthz", nil))
	if recorder.Code != http.StatusOK {
		t.Fatal(recorder.Code)
	}
	body := recorder.Body.String()
	if !strings.Contains(body, `"ok":true`) || !strings.Contains(body, `"emcp_ws":false`) {
		t.Fatal(body)
	}
	if control.Connected() {
		t.Fatal("expected the socket to stay down")
	}
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("control did not stop")
	}
}

func TestControlReconnectsAndResendsUnackedEvents(t *testing.T) {
	token := strings.Repeat("c", 32)
	eventID := "evt-reconnect"
	body := []byte(`{"type":"event","eventId":"evt-reconnect","name":"call.ended"}`)
	var mu sync.Mutex
	var got []string
	sessions := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		proto := r.Header.Get("Sec-WebSocket-Protocol")
		conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{proto}})
		if err != nil {
			return
		}
		defer conn.CloseNow()
		mu.Lock()
		sessions++
		which := sessions
		mu.Unlock()
		for range 2 {
			_, data, err := conn.Read(r.Context())
			if err != nil {
				return
			}
			mu.Lock()
			got = append(got, string(data))
			mu.Unlock()
		}
		if which == 1 {
			return
		}
		<-r.Context().Done()
	}))
	defer server.Close()

	cfg := Config{
		EmcpWSURL:      "ws" + strings.TrimPrefix(server.URL, "http"),
		BridgeToken:    token,
		WSHeartbeat:    time.Hour,
		WSReconnectMax: 30 * time.Second,
	}
	control := NewControl(cfg, NewRegistry(), NewMetrics())
	control.unit = 20 * time.Millisecond
	control.Enqueue(eventID, body)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		control.Run(ctx)
		close(done)
	}()

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		hellos, events := countFrames(got)
		mu.Unlock()
		if hellos >= 2 && events >= 2 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("control did not stop")
	}
	mu.Lock()
	defer mu.Unlock()
	hellos, events := countFrames(got)
	if sessions < 2 || hellos < 2 || events < 2 {
		t.Fatalf("sessions %d hellos %d events %d %v", sessions, hellos, events, got)
	}
}

func countFrames(frames []string) (hellos, events int) {
	for _, raw := range frames {
		if strings.Contains(raw, `"type":"hello"`) {
			hellos++
		}
		if strings.Contains(raw, `"type":"event"`) && strings.Contains(raw, "evt-reconnect") {
			events++
		}
	}
	return hellos, events
}
