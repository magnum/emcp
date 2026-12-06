package main

import (
	"sort"
	"sync"
	"time"
)

// Call is the bridge view of one phone call. The audio goroutine does not
// hold Registry.mu while reading or writing frames.
type Call struct {
	ID        string
	Direction string
	From      string
	To        string
	State     string
	Started   time.Time
	Ended     time.Time
	EndReason string
	ChannelID string
	MediaID   string
}

type Registry struct {
	mu       sync.Mutex
	calls    map[string]*Call
	channels map[string]string
}

func NewRegistry() *Registry {
	return &Registry{calls: map[string]*Call{}, channels: map[string]string{}}
}

func (r *Registry) Up(call Call) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if current := r.calls[call.ID]; current != nil && current.State == "up" {
		if call.From != "" {
			current.From = call.From
		}
		if call.To != "" {
			current.To = call.To
		}
		if call.Direction != "" {
			current.Direction = call.Direction
		}
		if call.ChannelID != "" {
			current.ChannelID = call.ChannelID
			r.channels[call.ChannelID] = call.ID
		}
		return
	}
	if call.Started.IsZero() {
		call.Started = time.Now().UTC()
	}
	if call.State == "" {
		call.State = "up"
	}
	if call.Direction == "" {
		call.Direction = "inbound"
	}
	stored := call
	r.calls[call.ID] = &stored
	if call.ChannelID != "" {
		r.channels[call.ChannelID] = call.ID
	}
}

func (r *Registry) BindMedia(callID, mediaID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if call := r.calls[callID]; call != nil {
		call.MediaID = mediaID
		r.channels[mediaID] = callID
	}
}

func (r *Registry) End(id, reason string) {
	if id == "" {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	call := r.calls[id]
	if call == nil || call.State == "ended" {
		return
	}
	call.State = "ended"
	call.Ended = time.Now().UTC()
	call.EndReason = reason
}

func (r *Registry) EndChannel(channelID, reason string) {
	r.mu.Lock()
	id := r.channels[channelID]
	r.mu.Unlock()
	r.End(id, reason)
}

func (r *Registry) Get(id string) (Call, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	call := r.calls[id]
	if call == nil {
		return Call{}, false
	}
	return *call, true
}

func (r *Registry) List(activeOnly bool, limit int) []Call {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]Call, 0, len(r.calls))
	for _, call := range r.calls {
		if activeOnly && call.State != "up" {
			continue
		}
		out = append(out, *call)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Started.After(out[j].Started) })
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}
