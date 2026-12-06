package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestEchoAttachUsesAudioSocketTCP(t *testing.T) {
	var got map[string]string
	var added string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		user, pass, ok := r.BasicAuth()
		if !ok || user != "emcp-voip" || pass != strings.Repeat("p", 32) {
			t.Errorf("auth")
		}
		switch {
		case strings.HasSuffix(r.URL.Path, "/answer"):
			w.WriteHeader(http.StatusNoContent)
		case strings.HasSuffix(r.URL.Path, "/externalMedia"):
			if err := json.NewDecoder(r.Body).Decode(&got); err != nil {
				t.Error(err)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"channel": map[string]string{"id": "media-1"}})
		case strings.HasSuffix(r.URL.Path, "/bridges"):
			_ = json.NewEncoder(w).Encode(map[string]string{"id": "bridge-1"})
		case strings.Contains(r.URL.Path, "/addChannel"):
			added = r.URL.Query().Get("channel")
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("path %s", r.URL.Path)
		}
	}))
	defer srv.Close()

	reg := NewRegistry()
	ari := &ARI{
		Config: Config{
			ARIURL:               srv.URL + "/ari",
			ARIUser:              "emcp-voip",
			ARIPassword:          strings.Repeat("p", 32),
			ARIApp:               "emcp-voip",
			AudioSocketAdvertise: "10.0.0.5:9092",
			Echo:                 true,
		},
		HTTP:     srv.Client(),
		Registry: reg,
		Metrics:  NewMetrics(),
	}
	raw := []byte(`{"type":"StasisStart","args":["inbound","777"],"channel":{"id":"chan-1","name":"PJSIP/trunk-0001","caller":{"number":"+390000000000"},"dialplan":{"exten":"777"}}}`)
	ari.HandleMessage(context.Background(), raw)
	if got["transport"] != "tcp" || got["encapsulation"] != "audiosocket" || got["format"] != "slin16" {
		t.Fatalf("%v", got)
	}
	if got["connection_type"] != "client" || got["direction"] != "both" || got["external_host"] != "10.0.0.5:9092" || got["data"] == "" {
		t.Fatalf("%v", got)
	}
	if !strings.Contains(added, "chan-1") || !strings.Contains(added, "media-1") {
		t.Fatal(added)
	}
	calls := reg.List(true, 10)
	if len(calls) != 1 || calls[0].To != "777" || calls[0].Direction != "inbound" {
		t.Fatalf("%+v", calls)
	}

	before := len(reg.List(true, 10))
	ari.HandleMessage(context.Background(), []byte(`{"type":"StasisStart","channel":{"id":"media-1","name":"AudioSocket/10.0.0.5:9092-1"}}`))
	if len(reg.List(true, 10)) != before {
		t.Fatal("media channel started another call")
	}
}

func TestShortBridgeTokenIsRejected(t *testing.T) {
	t.Setenv("BRIDGE_TOKEN", "short")
	if _, err := Load(); err == nil {
		t.Fatal("expected error")
	}
}
