package main

import (
	"encoding/hex"
	"net"
	"sync"
)

// MediaHub matches an AudioSocket UUID to the conversation that asked Asterisk
// for that externalMedia channel. Unclaimed sockets stay on the echo path.
type MediaHub struct {
	mu       sync.Mutex
	handlers map[string]func(net.Conn)
}

func (h *MediaHub) Expect(id string, fn func(net.Conn)) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.handlers == nil {
		h.handlers = map[string]func(net.Conn){}
	}
	h.handlers[id] = fn
}

func (h *MediaHub) Cancel(id string) {
	h.Expect(id, func(conn net.Conn) { conn.Close() })
}

func (h *MediaHub) Claim(payload []byte, conn net.Conn) bool {
	if len(payload) != 16 {
		return false
	}
	id := hex.EncodeToString(payload)
	h.mu.Lock()
	fn := h.handlers[id]
	if fn != nil {
		delete(h.handlers, id)
	}
	h.mu.Unlock()
	if fn == nil {
		return false
	}
	go fn(conn)
	return true
}
