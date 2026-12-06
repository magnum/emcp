package main

import (
	"context"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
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
	audio, err := net.Listen("tcp", cfg.AudioSocketListen)
	if err != nil {
		return err
	}
	defer audio.Close()
	go (&AudioSocket{Registry: registry, Metrics: metrics}).Serve(audio)

	server := &http.Server{
		Addr:    cfg.APIListen,
		Handler: (&API{Config: cfg, Registry: registry, Metrics: metrics}).Handler(),
	}
	go func() { _ = server.ListenAndServe() }()
	defer server.Close()

	control := NewControl(cfg, registry, metrics)
	outbound := &Outbound{Config: cfg, Registry: registry, Events: control}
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
