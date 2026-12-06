package main

import (
	"fmt"
	"math"
	"sort"
	"sync"
	"sync/atomic"
)

const sampleCap = 512

// Metrics exposes turn_latency_ms and tool_latency_ms so phase 2 can read
// p50 and p95 from /metrics. Phase 0 records echo frames and ARI state.
type Metrics struct {
	Echoed atomic.Uint64
	ARIUp  atomic.Uint32
	turns  *latency
	tools  *latency
}

func NewMetrics() *Metrics {
	return &Metrics{turns: newLatency(), tools: newLatency()}
}

func (m *Metrics) ObserveTurn(ms float64) { m.turns.Observe(ms) }
func (m *Metrics) ObserveTool(ms float64) { m.tools.Observe(ms) }

func (m *Metrics) Text() string {
	return m.turns.prom("turn_latency_ms", "Milliseconds from speech_stopped to the first audio frame sent to Asterisk.") +
		m.tools.prom("tool_latency_ms", "Milliseconds a fast tool took inside the bridge.") +
		fmt.Sprintf("# TYPE audiosocket_frames_echoed_total counter\naudiosocket_frames_echoed_total %d\n", m.Echoed.Load()) +
		fmt.Sprintf("# TYPE ari_up gauge\nari_up %d\n", m.ARIUp.Load())
}

type latency struct {
	mu      sync.Mutex
	samples []float64
	sum     float64
	count   uint64
}

func newLatency() *latency { return &latency{} }

func (l *latency) Observe(ms float64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.count++
	l.sum += ms
	l.samples = append(l.samples, ms)
	if len(l.samples) > sampleCap {
		l.samples = append([]float64(nil), l.samples[len(l.samples)-sampleCap:]...)
	}
}

func (l *latency) snapshot() (p50, p95, sum float64, count uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return quantile(l.samples, 0.50), quantile(l.samples, 0.95), l.sum, l.count
}

func (l *latency) prom(name, help string) string {
	p50, p95, sum, count := l.snapshot()
	return fmt.Sprintf(
		"# HELP %s %s\n# TYPE %s summary\n%s{quantile=\"0.5\"} %g\n%s{quantile=\"0.95\"} %g\n%s_sum %g\n%s_count %d\n",
		name, help, name, name, p50, name, p95, name, sum, name, count,
	)
}

func quantile(values []float64, p float64) float64 {
	if len(values) == 0 {
		return 0
	}
	sorted := append([]float64(nil), values...)
	sort.Float64s(sorted)
	idx := int(math.Ceil(p*float64(len(sorted)))) - 1
	if idx < 0 {
		idx = 0
	}
	if idx >= len(sorted) {
		idx = len(sorted) - 1
	}
	return sorted[idx]
}
