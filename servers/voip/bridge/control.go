package main

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"math/rand/v2"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

const (
	bridgeVersion = "0.1.0"
	maxQueued     = 200
)

// Control is the outbound WebSocket to emcp. Audio and ARI do not use this
// connection: if it drops, a live call keeps its media path.
type Control struct {
	Config   Config
	Registry *Registry
	Metrics  *Metrics
	Outbound *Outbound
	Fast     *Fast
	unit     time.Duration

	mu      sync.Mutex
	policy  []byte
	unacked []outbound
	notify  chan struct{}
	up      bool
}

type outbound struct {
	id   string
	body []byte
	sent bool
}

func NewControl(cfg Config, registry *Registry, metrics *Metrics) *Control {
	return &Control{
		Config:   cfg,
		Registry: registry,
		Metrics:  metrics,
		notify:   make(chan struct{}, 1),
	}
}

func (c *Control) Connected() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.up
}

func (c *Control) LastPolicy() []byte {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]byte(nil), c.policy...)
}

// Enqueue keeps an event until emcp acks it. A down socket does not drop it.
func (c *Control) Enqueue(eventID string, body []byte) {
	c.mu.Lock()
	c.unacked = append(c.unacked, outbound{id: eventID, body: append([]byte(nil), body...)})
	if len(c.unacked) > maxQueued {
		c.unacked = append([]outbound(nil), c.unacked[len(c.unacked)-maxQueued:]...)
	}
	c.mu.Unlock()
	c.kick()
}

func (c *Control) Run(ctx context.Context) {
	attempt := 0
	for {
		if ctx.Err() != nil {
			return
		}
		established, err := c.session(ctx)
		c.setConnected(false)
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			log.Print(safeDialError(err, c.Config.BridgeToken))
		}
		if established {
			attempt = 0
		}
		if err = c.wait(ctx, attempt); err != nil {
			return
		}
		if !established {
			attempt++
		}
	}
}

func (c *Control) session(ctx context.Context) (bool, error) {
	conn, _, err := websocket.Dial(ctx, c.Config.EmcpWSURL, &websocket.DialOptions{
		HTTPHeader:   http.Header{"Authorization": []string{"Bearer " + c.Config.BridgeToken}},
		Subprotocols: []string{"emcp-voip." + c.Config.BridgeToken},
	})
	if err != nil {
		return false, err
	}
	defer conn.CloseNow()
	conn.SetReadLimit(1 << 20)

	incoming := make(chan map[string]any, 8)
	readErr := make(chan error, 1)
	go func() {
		for {
			_, data, err := conn.Read(ctx)
			if err != nil {
				readErr <- err
				return
			}
			var message map[string]any
			if json.Unmarshal(data, &message) != nil {
				continue
			}
			incoming <- message
		}
	}()

	if err := c.writeHello(ctx, conn); err != nil {
		return false, err
	}
	c.setConnected(true)
	c.kick()

	missed := 0
	heartbeat := c.Config.WSHeartbeat
	if heartbeat <= 0 {
		heartbeat = 15 * time.Second
	}
	ticker := time.NewTicker(heartbeat)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return true, ctx.Err()
		case <-readErr:
			return true, errors.New("emcp websocket closed")
		case <-c.notify:
			if err := c.flush(ctx, conn); err != nil {
				return true, err
			}
		case message := <-incoming:
			if message["type"] == "pong" {
				missed = 0
			}
			c.handle(ctx, conn, message)
		case <-ticker.C:
			missed++
			if missed > 3 {
				return true, errors.New("emcp heartbeat missed")
			}
			if err := writeMessage(ctx, conn, map[string]any{"type": "ping", "ts": time.Now().UnixMilli()}); err != nil {
				return true, err
			}
		}
	}
}

func (c *Control) handle(ctx context.Context, conn *websocket.Conn, message map[string]any) {
	switch message["type"] {
	case "pong":
	case "policy_sync":
		raw, err := json.Marshal(message)
		if err == nil {
			c.mu.Lock()
			c.policy = raw
			c.mu.Unlock()
		}
		if c.Fast != nil {
			c.Fast.Invalidate()
		}
	case "ack":
		if id, ok := message["eventId"].(string); ok {
			c.drop(id)
		}
	case "command":
		c.answer(ctx, conn, message)
	}
}

func (c *Control) answer(ctx context.Context, conn *websocket.Conn, message map[string]any) {
	op, _ := message["op"].(string)
	ack := map[string]any{"type": "ack", "commandId": message["commandId"], "ok": true}
	switch op {
	case "list":
		ack["result"] = callViews(c.Registry.List(true, 50))
	case "status":
		args, _ := message["args"].(map[string]any)
		id, _ := args["call_id"].(string)
		call, found := c.Registry.Get(id)
		if !found {
			ack["ok"] = false
			ack["error"] = "not_found"
		} else {
			ack["result"] = view(call, time.Now().UTC())
		}
	case "start":
		args, _ := message["args"].(map[string]any)
		if c.Outbound == nil {
			ack["ok"] = false
			ack["error"] = "unsupported"
			break
		}
		result, err := c.Outbound.Prepare(args)
		if err != nil {
			ack["ok"] = false
			ack["error"] = err.Error()
			break
		}
		ack["result"] = result
		if err := writeMessage(ctx, conn, ack); err != nil {
			return
		}
		if id, _ := result["call_id"].(string); id != "" {
			c.Outbound.Begin(id)
		}
		return
	case "say", "inject", "hangup":
		args, _ := message["args"].(map[string]any)
		if c.Outbound == nil {
			ack["ok"] = false
			ack["error"] = "unsupported"
			break
		}
		if err := c.Outbound.commandTalk(op, args); err != nil {
			ack["ok"] = false
			ack["error"] = err.Error()
		}
	default:
		ack["ok"] = false
		ack["error"] = "unsupported"
	}
	_ = writeMessage(ctx, conn, ack)
}

func (c *Control) writeHello(ctx context.Context, conn *websocket.Conn) error {
	return writeMessage(ctx, conn, map[string]any{
		"type":        "hello",
		"version":     bridgeVersion,
		"activeCalls": callViews(c.Registry.List(true, 50)),
	})
}

func (c *Control) flush(ctx context.Context, conn *websocket.Conn) error {
	c.mu.Lock()
	pending := make([]outbound, 0, len(c.unacked))
	for _, item := range c.unacked {
		if !item.sent {
			pending = append(pending, item)
		}
	}
	c.mu.Unlock()
	for _, item := range pending {
		if err := conn.Write(ctx, websocket.MessageText, item.body); err != nil {
			return err
		}
		c.markSent(item.id)
	}
	return nil
}

func (c *Control) markSent(id string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for i := range c.unacked {
		if c.unacked[i].id == id {
			c.unacked[i].sent = true
		}
	}
}

func (c *Control) drop(id string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	kept := c.unacked[:0]
	for _, item := range c.unacked {
		if item.id != id {
			kept = append(kept, item)
		}
	}
	c.unacked = kept
}

func (c *Control) setConnected(up bool) {
	if c.Metrics != nil {
		if up {
			c.Metrics.EmcpUp.Store(1)
		} else {
			c.Metrics.EmcpUp.Store(0)
		}
	}
	c.mu.Lock()
	c.up = up
	if !up {
		for i := range c.unacked {
			c.unacked[i].sent = false
		}
	}
	c.mu.Unlock()
}

func (c *Control) kick() {
	select {
	case c.notify <- struct{}{}:
	default:
	}
}

func (c *Control) wait(ctx context.Context, attempt int) error {
	delay := time.Duration(float64(backoffBase(attempt)) / float64(time.Second) * float64(c.scale()))
	if delay > 0 {
		jitter := delay / 5
		if jitter > 0 {
			delay += time.Duration(rand.Int64N(int64(jitter)))
		}
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

func (c *Control) scale() time.Duration {
	if c.unit > 0 {
		return c.unit
	}
	return time.Second
}

func backoffBase(attempt int) time.Duration {
	if attempt < 0 {
		attempt = 0
	}
	if attempt > 4 {
		return 30 * time.Second
	}
	delay := time.Second << attempt
	if delay > 30*time.Second {
		return 30 * time.Second
	}
	return delay
}

func writeMessage(ctx context.Context, conn *websocket.Conn, payload any) error {
	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	return conn.Write(ctx, websocket.MessageText, body)
}

func safeDialError(err error, token string) string {
	if err == nil {
		return ""
	}
	text := err.Error()
	if token != "" && strings.Contains(text, token) {
		return "emcp websocket unavailable"
	}
	return text
}
