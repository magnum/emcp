package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"time"
)

// Config is the bridge process environment. Secrets stay in the fields and
// are never written to logs.
type Config struct {
	ARIURL               string
	ARIUser              string
	ARIPassword          string
	ARIApp               string
	AudioSocketListen    string
	AudioSocketAdvertise string
	APIListen            string
	BridgeToken          string
	Echo                 bool
	EmcpWSURL            string
	EmcpPublicURL        string
	WSHeartbeat          time.Duration
	WSReconnectMax       time.Duration
	OutboundEndpoint     string
	SoundsDir            string
	AnnounceVoice        string
}

func Load() (Config, error) {
	cfg := Config{
		ARIURL:               os.Getenv("ARI_URL"),
		ARIUser:              getenv("ARI_USER", "bot1"),
		ARIPassword:          os.Getenv("ARI_PASSWORD"),
		ARIApp:               getenv("ARI_APP", "emcp-voip"),
		AudioSocketListen:    getenv("AUDIOSOCKET_LISTEN", "127.0.0.1:9092"),
		AudioSocketAdvertise: getenv("AUDIOSOCKET_ADVERTISE", "127.0.0.1:9092"),
		APIListen:            getenv("METRICS_LISTEN", getenv("API_LISTEN", "127.0.0.1:8443")),
		BridgeToken:          os.Getenv("BRIDGE_TOKEN"),
		Echo:                 envOn("ECHO"),
		EmcpWSURL:            strings.TrimSpace(os.Getenv("EMCP_BRIDGE_WS_URL")),
		EmcpPublicURL:        strings.TrimRight(strings.TrimSpace(os.Getenv("EMCP_PUBLIC_URL")), "/"),
		WSHeartbeat:          secondsEnv("WS_HEARTBEAT_S", 15*time.Second),
		WSReconnectMax:       secondsEnv("WS_RECONNECT_MAX_S", 30*time.Second),
		OutboundEndpoint:     getenv("OUTBOUND_ENDPOINT_TEMPLATE", "PJSIP/{number}@trunk-uscita"),
		SoundsDir:            getenv("ASTERISK_SOUNDS_DIR", "/asterisk-sounds"),
		AnnounceVoice:        getenv("ANNOUNCE_VOICE", "it"),
	}
	if len(cfg.BridgeToken) < 32 {
		return Config{}, errors.New("BRIDGE_TOKEN must be at least 32 characters")
	}
	if err := requireLoopback("AUDIOSOCKET_LISTEN", cfg.AudioSocketListen); err != nil {
		return Config{}, err
	}
	if err := requireLoopback("AUDIOSOCKET_ADVERTISE", cfg.AudioSocketAdvertise); err != nil {
		return Config{}, err
	}
	if err := requireLoopback("METRICS_LISTEN", cfg.APIListen); err != nil {
		return Config{}, err
	}
	if cfg.EmcpWSURL != "" && !strings.HasPrefix(cfg.EmcpWSURL, "ws://") && !strings.HasPrefix(cfg.EmcpWSURL, "wss://") {
		return Config{}, errors.New("EMCP_BRIDGE_WS_URL must start with ws:// or wss://")
	}
	return cfg, nil
}

func requireLoopback(label, addr string) error {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("%s must be 127.0.0.1:port", label)
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("%s must use 127.0.0.1", label)
	}
	return nil
}

func getenv(key, fallback string) string {
	if value := strings.TrimSpace(os.Getenv(key)); value != "" {
		return value
	}
	return fallback
}

func secondsEnv(key string, fallback time.Duration) time.Duration {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return fallback
	}
	seconds, err := strconv.Atoi(raw)
	if err != nil || seconds < 1 {
		return fallback
	}
	return time.Duration(seconds) * time.Second
}

func envOn(key string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(key))) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}
