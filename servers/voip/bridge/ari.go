package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/coder/websocket"
)

// ARI talks to Asterisk. AudioSocket externalMedia requires a UUID in data;
// without it Asterisk answers 400 "data can not be empty".
type ARI struct {
	Config   Config
	HTTP     *http.Client
	Registry *Registry
	Metrics  *Metrics
	Outbound *Outbound
}

type stasisEvent struct {
	Type    string   `json:"type"`
	Args    []string `json:"args"`
	Channel ariChan  `json:"channel"`
}

type ariChan struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	Caller struct {
		Number string `json:"number"`
	} `json:"caller"`
	Dialplan struct {
		Exten string `json:"exten"`
	} `json:"dialplan"`
}

func (a *ARI) RunEvents(ctx context.Context) {
	for {
		if ctx.Err() != nil {
			return
		}
		err := a.consume(ctx)
		a.Metrics.ARIUp.Store(0)
		if err != nil && ctx.Err() == nil {
			select {
			case <-ctx.Done():
				return
			case <-time.After(2 * time.Second):
			}
		}
	}
}

func (a *ARI) consume(ctx context.Context) error {
	target, err := EventsURL(a.Config.ARIURL, a.Config.ARIApp)
	if err != nil {
		return err
	}
	header := http.Header{}
	if a.Config.ARIUser != "" {
		header.Set("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte(a.Config.ARIUser+":"+a.Config.ARIPassword)))
	}
	conn, _, err := websocket.Dial(ctx, target, &websocket.DialOptions{HTTPHeader: header})
	if err != nil {
		return err
	}
	defer conn.Close(websocket.StatusNormalClosure, "")
	conn.SetReadLimit(1 << 20)
	a.Metrics.ARIUp.Store(1)
	for {
		_, data, err := conn.Read(ctx)
		if err != nil {
			return err
		}
		a.HandleMessage(ctx, data)
	}
}

func (a *ARI) HandleMessage(ctx context.Context, data []byte) {
	var event stasisEvent
	if err := json.Unmarshal(data, &event); err != nil {
		return
	}
	switch event.Type {
	case "StasisStart":
		if skipMediaChannel(event.Channel.Name) {
			return
		}
		if a.Outbound != nil && a.Outbound.HandleStasis(ctx, event) {
			return
		}
		if !a.Config.Echo {
			return
		}
		if err := a.attachEcho(ctx, event); err != nil {
			return
		}
	case "PlaybackFinished":
		var playback struct {
			Playback struct {
				ID string `json:"id"`
			} `json:"playback"`
		}
		if json.Unmarshal(data, &playback) == nil && a.Outbound != nil {
			a.Outbound.HandlePlayback(ctx, playback.Playback.ID)
		}
	case "StasisEnd", "ChannelHangupRequest", "ChannelDestroyed":
		if a.Outbound != nil && a.Outbound.HandleGone(event.Channel.ID) {
			return
		}
		a.Registry.EndChannel(event.Channel.ID, strings.ToLower(event.Type))
	}
}

func (a *ARI) attachEcho(ctx context.Context, event stasisEvent) error {
	raw, text, err := newUUID()
	if err != nil {
		return err
	}
	callID, _ := callIDFromUUID(raw[:])
	direction := "inbound"
	if len(event.Args) > 0 && event.Args[0] == "outbound" {
		direction = "outbound"
	}
	to := event.Channel.Dialplan.Exten
	if len(event.Args) > 1 {
		to = event.Args[1]
	}
	a.Registry.Up(Call{
		ID:        callID,
		Direction: direction,
		From:      event.Channel.Caller.Number,
		To:        to,
		ChannelID: event.Channel.ID,
	})
	if _, status, err := a.do(ctx, http.MethodPost, "/channels/"+url.PathEscape(event.Channel.ID)+"/answer", nil); err != nil {
		return err
	} else if status >= 400 && status != http.StatusConflict {
		return fmt.Errorf("ari answer status %d", status)
	}
	mediaID, err := a.externalMedia(ctx, text)
	if err != nil {
		return err
	}
	a.Registry.BindMedia(callID, mediaID)
	bridgeID, err := a.createBridge(ctx)
	if err != nil {
		return err
	}
	joined := event.Channel.ID + "," + mediaID
	path := "/bridges/" + url.PathEscape(bridgeID) + "/addChannel?channel=" + url.QueryEscape(joined)
	if _, status, err := a.do(ctx, http.MethodPost, path, nil); err != nil {
		return err
	} else if status >= 400 {
		return fmt.Errorf("ari addChannel status %d", status)
	}
	return nil
}

func (a *ARI) externalMedia(ctx context.Context, data string) (string, error) {
	body, status, err := a.do(ctx, http.MethodPost, "/channels/externalMedia", map[string]string{
		"app":             a.Config.ARIApp,
		"external_host":   a.Config.AudioSocketAdvertise,
		"format":          "slin16",
		"transport":       "tcp",
		"encapsulation":   "audiosocket",
		"connection_type": "client",
		"direction":       "both",
		"data":            data,
	})
	if err != nil {
		return "", err
	}
	if status >= 400 {
		return "", fmt.Errorf("ari externalMedia status %d", status)
	}
	var parsed struct {
		ID      string `json:"id"`
		Channel struct {
			ID string `json:"id"`
		} `json:"channel"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil {
		return "", err
	}
	if parsed.Channel.ID != "" {
		return parsed.Channel.ID, nil
	}
	if parsed.ID == "" {
		return "", fmt.Errorf("ari externalMedia missing channel id")
	}
	return parsed.ID, nil
}

func (a *ARI) createBridge(ctx context.Context) (string, error) {
	body, status, err := a.do(ctx, http.MethodPost, "/bridges?type=mixing", nil)
	if err != nil {
		return "", err
	}
	if status >= 400 {
		return "", fmt.Errorf("ari bridge status %d", status)
	}
	var parsed struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(body, &parsed); err != nil || parsed.ID == "" {
		return "", fmt.Errorf("ari bridge missing id")
	}
	return parsed.ID, nil
}

func (a *ARI) do(ctx context.Context, method, path string, payload any) ([]byte, int, error) {
	endpoint := strings.TrimRight(a.Config.ARIURL, "/") + path
	var reader io.Reader
	if payload != nil {
		raw, err := json.Marshal(payload)
		if err != nil {
			return nil, 0, err
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, reader)
	if err != nil {
		return nil, 0, err
	}
	if payload != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if a.Config.ARIUser != "" {
		req.SetBasicAuth(a.Config.ARIUser, a.Config.ARIPassword)
	}
	client := a.HTTP
	if client == nil {
		// Originate waits for Asterisk to create the channel, not for the answer.
		// The tool ack has already been sent on the other side of this call.
		client = &http.Client{Timeout: 35 * time.Second}
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	// The body can echo request fields. Keep only the JSON we decode, capped.
	limited := io.LimitReader(resp.Body, 1<<16)
	raw, err := io.ReadAll(limited)
	if err != nil {
		return nil, resp.StatusCode, err
	}
	return raw, resp.StatusCode, nil
}

func EventsURL(ariURL, app string) (string, error) {
	parsed, err := url.Parse(ariURL)
	if err != nil {
		return "", err
	}
	switch parsed.Scheme {
	case "http":
		parsed.Scheme = "ws"
	case "https":
		parsed.Scheme = "wss"
	default:
		return "", fmt.Errorf("ari url scheme")
	}
	parsed.Path = strings.TrimRight(parsed.Path, "/") + "/events"
	query := parsed.Query()
	query.Set("app", app)
	parsed.RawQuery = query.Encode()
	parsed.User = nil
	return parsed.String(), nil
}

func skipMediaChannel(name string) bool {
	return strings.Contains(name, "AudioSocket") || strings.Contains(name, "UnicastRTP")
}

func newUUID() ([16]byte, string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return raw, "", err
	}
	raw[6] = (raw[6] & 0x0f) | 0x40
	raw[8] = (raw[8] & 0x3f) | 0x80
	text := fmt.Sprintf("%x-%x-%x-%x-%x", raw[0:4], raw[4:6], raw[6:8], raw[8:10], raw[10:16])
	return raw, text, nil
}
