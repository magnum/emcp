package main

import (
	"context"
	"io"
	"net/http"
	"time"
)

// MeasureHTTP samples GET url from this process. The number that belongs in
// the latency budget is the one measured on srv2, not on a developer machine.
func MeasureHTTP(ctx context.Context, url string, samples int) ([]float64, error) {
	if samples < 1 {
		samples = 1
	}
	client := &http.Client{Timeout: 3 * time.Second}
	out := make([]float64, 0, samples)
	var last error
	for range samples {
		started := time.Now()
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		if err != nil {
			return nil, err
		}
		res, err := client.Do(req)
		if err != nil {
			last = err
			continue
		}
		_, _ = io.Copy(io.Discard, res.Body)
		res.Body.Close()
		if res.StatusCode >= 200 && res.StatusCode < 500 {
			out = append(out, float64(time.Since(started).Microseconds())/1000)
		}
	}
	if len(out) == 0 {
		return nil, last
	}
	return out, nil
}
