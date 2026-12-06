package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/json"
	"net/http"
	"strconv"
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
	mux.HandleFunc("GET /calls", a.authorized(a.list))
	mux.HandleFunc("GET /calls/{id}", a.authorized(a.show))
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
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"echo":        a.Config.Echo,
		"ari":         ari,
		"audiosocket": "listening",
	})
}

func (a *API) metrics(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain; version=0.0.4")
	_, _ = w.Write([]byte(a.Metrics.Text()))
}

func (a *API) list(w http.ResponseWriter, r *http.Request) {
	active := r.URL.Query().Get("active") != "0"
	limit := 10
	if raw := r.URL.Query().Get("limit"); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 1 || parsed > 50 {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "limit"})
			return
		}
		limit = parsed
	}
	writeJSON(w, http.StatusOK, map[string]any{"calls": a.views(a.Registry.List(active, limit))})
}

func (a *API) show(w http.ResponseWriter, r *http.Request) {
	call, ok := a.Registry.Get(r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "not_found"})
		return
	}
	writeJSON(w, http.StatusOK, view(call, time.Now().UTC()))
}

func (a *API) authorized(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !tokenOK(r.Header.Get("X-Bridge-Token"), a.Config.BridgeToken) {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		next(w, r)
	}
}

func tokenOK(got, want string) bool {
	if len(want) < 32 || got == "" {
		return false
	}
	sumGot := sha256.Sum256([]byte(got))
	sumWant := sha256.Sum256([]byte(want))
	return hmac.Equal(sumGot[:], sumWant[:])
}

func (a *API) views(calls []Call) []map[string]any {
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
	return map[string]any{
		"call_id":          call.ID,
		"direction":        call.Direction,
		"from":             call.From,
		"to":               call.To,
		"state":            call.State,
		"started_at":       call.Started.Format(time.RFC3339),
		"duration_s":       seconds,
		"pending_requests": []any{},
	}
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}
