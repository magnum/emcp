package main

import (
	"errors"
	"os"
	"strings"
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
}

func Load() (Config, error) {
	cfg := Config{
		ARIURL:               os.Getenv("ARI_URL"),
		ARIUser:              os.Getenv("ARI_USER"),
		ARIPassword:          os.Getenv("ARI_PASSWORD"),
		ARIApp:               getenv("ARI_APP", "emcp-voip"),
		AudioSocketListen:    getenv("AUDIOSOCKET_LISTEN", "0.0.0.0:9092"),
		AudioSocketAdvertise: getenv("AUDIOSOCKET_ADVERTISE", "127.0.0.1:9092"),
		APIListen:            getenv("API_LISTEN", "0.0.0.0:8443"),
		BridgeToken:          os.Getenv("BRIDGE_TOKEN"),
		Echo:                 envOn("ECHO"),
	}
	if len(cfg.BridgeToken) < 32 {
		return Config{}, errors.New("BRIDGE_TOKEN must be at least 32 characters")
	}
	return cfg, nil
}

func getenv(key, fallback string) string {
	if value := strings.TrimSpace(os.Getenv(key)); value != "" {
		return value
	}
	return fallback
}

func envOn(key string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(key))) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}
