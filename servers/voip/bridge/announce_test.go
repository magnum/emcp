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

	"github.com/coder/websocket"
)

func TestAnnounceAckArrivesBeforeOriginate(t *testing.T) {
	release := make(chan struct{})
	var once sync.Once
	unblock := func() { once.Do(func() { close(release) }) }
	got := make(chan *http.Request, 1)
	ari := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("endpoint") == "" {
			http.NotFound(w, r)
			return
		}
		got <- r.Clone(r.Context())
		<-release
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"id":"ch-1"}`)
	}))
	defer ari.Close()
	defer unblock()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	accepted := make(chan *websocket.Conn, 1)
	emcp := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		accepted <- conn
		<-r.Context().Done()
	}))
	defer emcp.Close()
	client, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(emcp.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer client.CloseNow()
	serverConn := <-accepted

	registry := NewRegistry()
	control := NewControl(Config{ARIApp: "emcp-voip"}, registry, NewMetrics())
	control.policy = []byte(`{"destAllowlist":["+390000000000"],"maxCallSeconds":60,"maxCallsPerDay":5,"maxConcurrent":1}`)
	outbound := &Outbound{
		Config:   Config{ARIURL: ari.URL, ARIApp: "emcp-voip", OutboundEndpoint: "PJSIP/{number}@trunk-uscita"},
		ARI:      &ARI{Config: Config{ARIURL: ari.URL, ARIApp: "emcp-voip"}, HTTP: ari.Client(), Registry: registry},
		Registry: registry,
		Events:   control,
		Speak: func(string) (string, func(), error) {
			return "sound:custom/emcp-test", func() {}, nil
		},
	}
	control.Outbound = outbound
	go control.answer(ctx, serverConn, map[string]any{
		"commandId": "cmd-1",
		"op":        "start",
		"args": map[string]any{
			"to":            "+390000000000",
			"mode":          "announce",
			"announce_text": "prova",
			"purpose":       "avviso",
			"max_seconds":   float64(60),
		},
	})

	readCtx, readCancel := context.WithTimeout(ctx, 300*time.Millisecond)
	defer readCancel()
	_, data, err := client.Read(readCtx)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"ok":true`) || !strings.Contains(string(data), `"status":"dialing"`) {
		t.Fatal(string(data))
	}
	unblock()
	select {
	case req := <-got:
		query := req.URL.Query()
		if query.Get("endpoint") != "PJSIP/390000000000@trunk-uscita" {
			t.Fatal(query.Get("endpoint"))
		}
		if query.Get("app") != "emcp-voip" || query.Get("timeout") != "30" || query.Get("callerId") != "" {
			t.Fatal(req.URL.RawQuery)
		}
		if !strings.HasPrefix(query.Get("appArgs"), "outbound,c-") {
			t.Fatal(query.Get("appArgs"))
		}
	case <-time.After(2 * time.Second):
		t.Fatal("originate did not start")
	}
}

func TestAnnounceRejectsBeforeAnyARIRequest(t *testing.T) {
	hits := 0
	ari := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { hits++ }))
	defer ari.Close()
	outbound := newTestOutbound(ari, `{"destAllowlist":["+390000000000"],"maxCallsPerDay":5,"maxConcurrent":1}`)
	if _, err := outbound.Prepare(map[string]any{"to": "+390000000001", "mode": "announce", "announce_text": "no"}); err == nil || err.Error() != "not_allowlisted" || hits != 0 {
		t.Fatal(err, hits)
	}
	if _, err := outbound.Prepare(map[string]any{"to": "+390000000000", "mode": "conversation", "purpose": "avviso"}); err == nil || err.Error() != "model_unconfigured" || hits != 0 {
		t.Fatal(err, hits)
	}
	if _, err := outbound.Prepare(map[string]any{"to": "+390000000000", "mode": "transfer", "announce_text": "no"}); err == nil || err.Error() != "mode_unsupported" || hits != 0 {
		t.Fatal(err, hits)
	}
}

func TestPlaybackFinishedEmitsOneEndedEvent(t *testing.T) {
	ari := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodDelete {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		http.NotFound(w, r)
	}))
	defer ari.Close()
	placed := newTestOutbound(ari, `{"destAllowlist":["+390000000000"],"maxCallsPerDay":5,"maxConcurrent":1}`)
	id := "c-" + strings.Repeat("a", 32)
	placed.Registry.Up(Call{ID: id, Direction: "outbound", To: "+390000000000", State: "dialing"})
	placed.Registry.BindChannel(id, "ch-1", true)
	placed.mu.Lock()
	placed.pending = map[string]*announceCall{
		id: {to: "+390000000000", text: "ciao", purpose: "avviso", channelID: "ch-1", playbackID: "pb-1"},
	}
	placed.mu.Unlock()

	if !placed.HandlePlayback(context.Background(), "pb-1") {
		t.Fatal("expected the playback to belong to the call")
	}
	if placed.HandleGone("ch-1") != true {
		t.Fatal("expected a later hangup to stay on the outbound call")
	}
	placed.Events.mu.Lock()
	queued := append([]outbound(nil), placed.Events.unacked...)
	placed.Events.mu.Unlock()
	if len(queued) != 1 || !strings.Contains(string(queued[0].body), `"name":"call.ended"`) || !strings.Contains(string(queued[0].body), `"endReason":"announce_done"`) {
		t.Fatalf("%d %#v", len(queued), queued)
	}
}

func TestDownsampleKeepsEightKilohertz(t *testing.T) {
	pcm := []byte{1, 0, 2, 0, 3, 0, 4, 0}
	out := downsampleTo8k(pcm, 16000)
	if len(out) != 4 || out[0] != 1 || out[2] != 3 {
		t.Fatalf("%v", out)
	}
}

func newTestOutbound(ari *httptest.Server, policy string) *Outbound {
	registry := NewRegistry()
	control := NewControl(Config{}, registry, NewMetrics())
	control.policy = []byte(policy)
	return &Outbound{
		Config:   Config{ARIURL: ari.URL, ARIApp: "emcp-voip"},
		ARI:      &ARI{Config: Config{ARIURL: ari.URL}, HTTP: ari.Client(), Registry: registry},
		Registry: registry,
		Events:   control,
		Speak: func(string) (string, func(), error) {
			return "sound:custom/emcp-test", func() {}, nil
		},
	}
}
