package main

import "sync"

// Pacer cuts model audio into 20 ms slin16 frames (640 bytes at 16 kHz) and
// holds two frames before the first take, so a single late chunk does not
// underrun the socket. Flush drops everything not yet written.
type Pacer struct {
	mu     sync.Mutex
	buf    []byte
	primed bool
	played int
}

func (p *Pacer) Push(pcm []byte) {
	if len(pcm) == 0 {
		return
	}
	p.mu.Lock()
	p.buf = append(p.buf, pcm...)
	if len(p.buf) >= 2*slin16Bytes {
		p.primed = true
	}
	p.mu.Unlock()
}

// Take returns the next 20 ms frame after the jitter buffer has primed.
func (p *Pacer) Take() ([]byte, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.primed || len(p.buf) < slin16Bytes {
		return nil, false
	}
	frame := append([]byte(nil), p.buf[:slin16Bytes]...)
	p.buf = append([]byte(nil), p.buf[slin16Bytes:]...)
	p.played += slin16Bytes
	return frame, true
}

// Flush stops playout. The result is how many milliseconds were already handed
// to the socket, which is the audio_end_ms of a barge-in truncate.
func (p *Pacer) Flush() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	played := p.played / 32
	p.buf = nil
	p.primed = false
	p.played = 0
	return played
}
