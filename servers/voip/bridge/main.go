package main

import (
	"context"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	cfg, err := Load()
	if err != nil {
		log.Print(err.Error())
		os.Exit(1)
	}
	if err := run(context.Background(), cfg); err != nil {
		log.Print(err.Error())
		os.Exit(1)
	}
}

func run(ctx context.Context, cfg Config) error {
	ctx, stop := signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM)
	defer stop()

	registry := NewRegistry()
	metrics := NewMetrics()
	hub := &MediaHub{}
	fast := NewFast(cfg)
	if fast.MCP != nil && fast.MCP.URL != "" {
		go warmFast(ctx, fast, registry)
	}
	audio, err := net.Listen("tcp", cfg.AudioSocketListen)
	if err != nil {
		return err
	}
	defer audio.Close()
	go (&AudioSocket{Registry: registry, Metrics: metrics, Hub: hub}).Serve(audio)

	server := &http.Server{
		Addr:    cfg.APIListen,
		Handler: (&API{Config: cfg, Registry: registry, Metrics: metrics}).Handler(),
	}
	go func() { _ = server.ListenAndServe() }()
	defer server.Close()

	control := NewControl(cfg, registry, metrics)
	control.Fast = fast
	outbound := &Outbound{Config: cfg, Registry: registry, Events: control, Hub: hub, Fast: fast}
	ari := &ARI{Config: cfg, Registry: registry, Metrics: metrics, Outbound: outbound}
	outbound.ARI = ari
	control.Outbound = outbound
	if cfg.ARIURL != "" {
		go ari.RunEvents(ctx)
	}
	if cfg.EmcpWSURL != "" {
		go control.Run(ctx)
	}
	if cfg.EmcpPublicURL != "" {
		go measurePublicRTT(ctx, cfg.EmcpPublicURL, metrics)
	}
	<-ctx.Done()
	return nil
}

func warmFast(ctx context.Context, fast *Fast, registry *Registry) {
	warm, cancel := context.WithTimeout(ctx, 5*time.Second)
	if err := fast.MCP.Warm(warm); err != nil {
		log.Print("fasttools unavailable")
	}
	cancel()
	ticker := time.NewTicker(10 * time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			refresh, stop := context.WithTimeout(ctx, 5*time.Second)
			_ = fast.MCP.Refresh(refresh, registry.CountActive())
			stop()
		}
	}
}

func measurePublicRTT(ctx context.Context, base string, metrics *Metrics) {
	samples, err := MeasureHTTP(ctx, base+"/up", 10)
	if err != nil || ctx.Err() != nil {
		return
	}
	for _, sample := range samples {
		metrics.ObserveRTT(sample)
	}
	p50, p95, ok := metrics.RTT()
	if ok {
		log.Printf("emcp http rtt p50=%.1fms p95=%.1fms", p50, p95)
	}
}
