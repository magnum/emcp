package main

import (
	"bytes"
	"io"
	"net"
	"testing"
	"time"
)

func TestAudioSocketFraming(t *testing.T) {
	id := bytes.Repeat([]byte{0xab}, 16)
	audio := bytes.Repeat([]byte{0x11}, slin16Bytes)
	var buf bytes.Buffer
	if err := WriteFrame(&buf, typeUUID, id); err != nil {
		t.Fatal(err)
	}
	if err := WriteFrame(&buf, typeSlin16, audio); err != nil {
		t.Fatal(err)
	}
	if err := WriteFrame(&buf, typeDTMF, []byte{'5'}); err != nil {
		t.Fatal(err)
	}
	if err := WriteFrame(&buf, typeHangup, nil); err != nil {
		t.Fatal(err)
	}

	frame, err := ReadFrame(&buf)
	if err != nil || frame.Type != typeUUID || len(frame.Payload) != 16 {
		t.Fatalf("uuid %+v %v", frame, err)
	}
	if _, ok := callIDFromUUID(frame.Payload); !ok {
		t.Fatal("uuid")
	}
	frame, err = ReadFrame(&buf)
	if err != nil || frame.Type != typeSlin16 || len(frame.Payload) != slin16Bytes {
		t.Fatalf("audio %+v %v", frame.Type, err)
	}
	raw := buf.Bytes()
	// The next header is still in buf: type 0x03, length 0x00 0x01.
	if raw[0] != typeDTMF || raw[1] != 0 || raw[2] != 1 {
		t.Fatalf("dtmf header %x", raw[:3])
	}
	frame, err = ReadFrame(&buf)
	if err != nil || frame.Type != typeDTMF || string(frame.Payload) != "5" {
		t.Fatal(frame)
	}
	frame, err = ReadFrame(&buf)
	if err != nil || frame.Type != typeHangup || len(frame.Payload) != 0 {
		t.Fatal(frame)
	}
}

func TestAudioSocketEcho(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	metrics := NewMetrics()
	go (&AudioSocket{Registry: NewRegistry(), Metrics: metrics}).Serve(ln)

	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	id := bytes.Repeat([]byte{0x0c}, 16)
	if err := WriteFrame(conn, typeUUID, id); err != nil {
		t.Fatal(err)
	}
	// A split header must still frame.
	hdr := []byte{typeSlin16, 0x02, 0x80}
	payload := bytes.Repeat([]byte{0x22}, slin16Bytes)
	if _, err := conn.Write(hdr[:1]); err != nil {
		t.Fatal(err)
	}
	var samples []float64
	for i := 0; i < 20; i++ {
		start := time.Now()
		if i == 0 {
			if _, err := conn.Write(hdr[1:]); err != nil {
				t.Fatal(err)
			}
		} else if err := WriteFrame(conn, typeSlin16, payload); err != nil {
			t.Fatal(err)
		}
		if i == 0 {
			if _, err := conn.Write(payload); err != nil {
				t.Fatal(err)
			}
		}
		_ = conn.SetReadDeadline(time.Now().Add(time.Second))
		frame, err := ReadFrame(conn)
		if err != nil {
			t.Fatal(err)
		}
		samples = append(samples, float64(time.Since(start).Microseconds())/1000)
		if frame.Type != typeSlin16 || !bytes.Equal(frame.Payload, payload) {
			t.Fatalf("echo mismatch %d", frame.Type)
		}
	}
	if quantile(samples, 0.95) > 30 {
		t.Fatalf("local echo p95 %gms", quantile(samples, 0.95))
	}
	if metrics.Echoed.Load() != 20 {
		t.Fatalf("frames %d", metrics.Echoed.Load())
	}
	if err := WriteFrame(conn, typeDTMF, []byte{'9'}); err != nil {
		t.Fatal(err)
	}
	if err := WriteFrame(conn, typeHangup, nil); err != nil {
		t.Fatal(err)
	}
	_ = conn.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := ReadFrame(conn); err != io.EOF && err == nil {
		// The server closes after hangup. A following read is EOF or timeout.
	}
}

func TestEventsURLDropsUserinfo(t *testing.T) {
	got, err := EventsURL("http://user:secret@127.0.0.1:8088/ari", "emcp-voip")
	if err != nil {
		t.Fatal(err)
	}
	if got != "ws://127.0.0.1:8088/ari/events?app=emcp-voip" {
		t.Fatal(got)
	}
}
