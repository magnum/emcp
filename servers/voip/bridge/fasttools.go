package main

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"time"
)

// calendarReads is the read-only Google Calendar allowlist. Creates and
// updates stay off this path; those go through delegate_to_mario.
var calendarReads = map[string]bool{
	"list_events":          true,
	"list_calendar_events": true,
	"get_events":           true,
	"list_events_for_day":  true,
}

// Fast runs the voice agent's read tools. A miss waits at most Timeout.
// The same server+tool+args inside TTL does not call the NAS again.
type Fast struct {
	Timeout  time.Duration
	Slow     time.Duration
	SlowList string
	TTL      time.Duration
	Entity   string
	Now      func() time.Time
	Run      func(ctx context.Context, server, tool string, args map[string]any) (map[string]any, error)
	MCP      *MCP

	mu    sync.Mutex
	cache map[string]cachedTool
}

type cachedTool struct {
	at     time.Time
	result map[string]any
}

func NewFast(cfg Config) *Fast {
	return &Fast{
		Timeout:  cfg.FastTimeout,
		Slow:     cfg.FastSlow,
		SlowList: cfg.FastSlowList,
		TTL:      cfg.FastTTL,
		Entity:   cfg.HomeEntity,
		Now:      time.Now,
		MCP:      NewMCP(cfg.FastURL, cfg.FastKey),
	}
}

func (f *Fast) Invalidate() {
	if f == nil {
		return
	}
	f.mu.Lock()
	f.cache = nil
	f.mu.Unlock()
}

func (f *Fast) timeoutFor(server, tool string) time.Duration {
	limit := f.Timeout
	if limit <= 0 {
		limit = 1500 * time.Millisecond
	}
	if f.matchesSlow(server, tool) {
		if f.Slow > limit {
			return f.Slow
		}
	}
	return limit
}

func (f *Fast) matchesSlow(server, tool string) bool {
	for _, item := range strings.Split(f.SlowList, ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			continue
		}
		serverName, toolName, ok := strings.Cut(item, ":")
		if !ok || serverName != server {
			continue
		}
		if toolName == "*" || toolName == tool {
			return true
		}
	}
	return false
}

func (f *Fast) allowed(server, tool string, args map[string]any) bool {
	switch server {
	case "googleworkspace":
		return calendarReads[tool]
	case "homeassistant":
		if f.Entity == "" || (tool != "get_state" && tool != "get_entity_state") {
			return false
		}
		entity, _ := args["entity_id"].(string)
		return entity == f.Entity
	default:
		return false
	}
}

// Call reads one allowlisted tool. refused and a cache hit return without Run.
// A transport error is unavailable and is not cached.
func (f *Fast) Call(ctx context.Context, server, tool string, args map[string]any) (map[string]any, error) {
	if args == nil {
		args = map[string]any{}
	}
	if !f.allowed(server, tool, args) {
		return map[string]any{"refused": true}, nil
	}
	if hit, ok := f.get(server, tool, args); ok {
		return hit, nil
	}
	var (
		result map[string]any
		err    error
	)
	if f.Run != nil {
		result, err = f.Run(ctx, server, tool, args)
	} else if f.MCP != nil && f.MCP.URL != "" {
		result, err = f.MCP.Call(ctx, server, tool, args)
	} else {
		return map[string]any{"unavailable": true}, errUnavailable
	}
	if err != nil {
		return map[string]any{"unavailable": true}, err
	}
	if result == nil {
		result = map[string]any{}
	}
	f.put(server, tool, args, result)
	return result, nil
}

func (f *Fast) get(server, tool string, args map[string]any) (map[string]any, bool) {
	if f.TTL <= 0 {
		return nil, false
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	item, ok := f.cache[cacheKey(server, tool, args)]
	if !ok || f.now().Sub(item.at) > f.TTL {
		return nil, false
	}
	return cloneMap(item.result), true
}

func (f *Fast) put(server, tool string, args, result map[string]any) {
	if f.TTL <= 0 {
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.cache == nil {
		f.cache = map[string]cachedTool{}
	}
	f.cache[cacheKey(server, tool, args)] = cachedTool{at: f.now(), result: cloneMap(result)}
}

func (f *Fast) now() time.Time {
	if f.Now != nil {
		return f.Now()
	}
	return time.Now()
}

func cacheKey(server, tool string, args map[string]any) string {
	raw, _ := json.Marshal(args)
	return server + "\x00" + tool + "\x00" + string(raw)
}

func cloneMap(in map[string]any) map[string]any {
	raw, err := json.Marshal(in)
	if err != nil {
		return map[string]any{}
	}
	var out map[string]any
	if json.Unmarshal(raw, &out) != nil || out == nil {
		return map[string]any{}
	}
	return out
}
