package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestMeasureHTTPRecordsSamples(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()
	samples, err := MeasureHTTP(context.Background(), server.URL+"/up", 5)
	if err != nil {
		t.Fatal(err)
	}
	if len(samples) != 5 {
		t.Fatalf("%v", samples)
	}
	metrics := NewMetrics()
	for _, sample := range samples {
		if sample < 0 {
			t.Fatal(sample)
		}
		metrics.ObserveRTT(sample)
	}
	p50, p95, ok := metrics.RTT()
	if !ok || p95 < p50 {
		t.Fatalf("p50 %v p95 %v ok %v", p50, p95, ok)
	}
}
