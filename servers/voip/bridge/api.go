package main

import (
	"encoding/json"
	"net/http"
	"time"
)

type API struct {
	Config   Config
	Registry *Registry
	Metrics  *Metrics
}

func (a *API) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", a.healthz)
	mux.HandleFunc("GET /metrics", a.metrics)
	return mux
}

func (a *API) healthz(w http.ResponseWriter, _ *http.Request) {
	ari := "disabled"
	if a.Config.ARIURL != "" {
		if a.Metrics.ARIUp.Load() == 1 {
			ari = "connected"
		} else {
			ari = "disconnected"
		}
	}
	body := map[string]any{
		"ok":          true,
		"echo":        a.Config.Echo,
		"ari":         ari,
		"audiosocket": "listening",
		"emcp_ws":     a.Metrics != nil && a.Metrics.EmcpUp.Load() == 1,
		"model_ws":    a.Metrics != nil && a.Metrics.ModelSessions.Load() > 0,
	}
	if a.Metrics != nil {
		if p50, p95, ok := a.Metrics.RTT(); ok {
			body["emcp_rtt_ms_p50"] = p50
			body["emcp_rtt_ms_p95"] = p95
		}
	}
	writeJSON(w, http.StatusOK, body)
}

func (a *API) metrics(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain; version=0.0.4")
	_, _ = w.Write([]byte(a.Metrics.Text()))
}

func callViews(calls []Call) []map[string]any {
	now := time.Now().UTC()
	out := make([]map[string]any, 0, len(calls))
	for _, call := range calls {
		out = append(out, view(call, now))
	}
	return out
}

func view(call Call, now time.Time) map[string]any {
	end := now
	if !call.Ended.IsZero() {
		end = call.Ended
	}
	seconds := int(end.Sub(call.Started).Seconds())
	if seconds < 0 {
		seconds = 0
	}
	pending := make([]any, 0, len(call.Pending))
	for _, item := range call.Pending {
		pending = append(pending, item)
	}
	body := map[string]any{
		"call_id":          call.ID,
		"direction":        call.Direction,
		"from":             call.From,
		"to":               call.To,
		"state":            call.State,
		"started_at":       call.Started.Format(time.RFC3339),
		"duration_s":       seconds,
		"pending_requests": pending,
	}
	if call.Outcome != "" {
		body["outcome"] = call.Outcome
	}
	if call.Outcome != "" || call.Details != "" || call.Inferred {
		body["details"] = map[string]any{"text": call.Details, "inferred": call.Inferred}
	}
	if len(call.Turns) > 0 {
		body["turns"] = call.Turns
	}
	return body
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
