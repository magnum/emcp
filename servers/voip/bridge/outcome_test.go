package main

import (
	"bytes"
	"context"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

func TestInferChatParsesOutcomeAndDoesNotLogTheTranscript(t *testing.T) {
	var gotAuth, gotBody string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		raw, _ := io.ReadAll(r.Body)
		gotBody = string(raw)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"{\"outcome\":\"declined\",\"details\":\"nessun tavolo alle 20:30\"}"}}]}`))
	}))
	defer server.Close()
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	outcome, details, ok := inferChat(context.Background(), server.URL, "test-key", "grok-4.7", "prenotare alle 20:30", []map[string]string{
		{"role": "caller", "text": "segreto-trascrizione"},
	})
	if !ok || outcome != "declined" || details != "nessun tavolo alle 20:30" {
		t.Fatalf("%s %s %v", outcome, details, ok)
	}
	if gotAuth != "Bearer test-key" || !strings.Contains(gotBody, `"model":"grok-4.7"`) || !strings.Contains(gotBody, "segreto-trascrizione") || !strings.Contains(gotBody, "prenotare alle 20:30") {
		t.Fatal(gotBody)
	}
	if strings.Contains(buf.String(), "segreto-trascrizione") || strings.Contains(buf.String(), "test-key") {
		t.Fatal(buf.String())
	}
}

func TestParseInferenceAcceptsFencedJSON(t *testing.T) {
	outcome, details, ok := parseInference([]byte("{\"choices\":[{\"message\":{\"content\":\"```json\\n{\\\"outcome\\\":\\\"pending\\\",\\\"details\\\":\\\"alle 21\\\"}\\n```\"}}]}"))
	if !ok || outcome != "pending" || details != "alle 21" {
		t.Fatalf("%s %s %v", outcome, details, ok)
	}
	if _, _, ok := parseInference([]byte(`{"choices":[{"message":{"content":"{\"outcome\":\"maybe\"}"}}]}`)); ok {
		t.Fatal("accepted an unknown outcome")
	}
}
