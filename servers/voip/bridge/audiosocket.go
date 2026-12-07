package main

import (
	"encoding/binary"
	"encoding/hex"
	"io"
	"net"
)

const (
	frameHeader      = 3
	typeHangup  byte = 0x00
	typeUUID    byte = 0x01
	typeDTMF    byte = 0x03
	typeSlin8   byte = 0x10
	typeSlin16  byte = 0x12
	slin16Bytes      = 640
)

// Frame is one AudioSocket message. Length is a big-endian uint16.
type Frame struct {
	Type    byte
	Payload []byte
}

func ReadFrame(r io.Reader) (Frame, error) {
	var hdr [frameHeader]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return Frame{}, err
	}
	n := int(binary.BigEndian.Uint16(hdr[1:3]))
	payload := make([]byte, n)
	if _, err := io.ReadFull(r, payload); err != nil {
		return Frame{}, err
	}
	return Frame{Type: hdr[0], Payload: payload}, nil
}

func WriteFrame(w io.Writer, kind byte, payload []byte) error {
	hdr := [frameHeader]byte{kind, 0, 0}
	binary.BigEndian.PutUint16(hdr[1:3], uint16(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err := w.Write(payload)
	return err
}

func callIDFromUUID(payload []byte) (string, bool) {
	if len(payload) != 16 {
		return "", false
	}
	return "c-" + hex.EncodeToString(payload), true
}

func isAudio(kind byte) bool {
	return kind >= typeSlin8 && kind <= 0x18
}

// AudioSocket accepts Asterisk TCP connections and, in echo mode, writes each
// audio frame back as soon as it arrives. DTMF digits are not logged.
type AudioSocket struct {
	Registry *Registry
	Metrics  *Metrics
	Hub      *MediaHub
}

func (s *AudioSocket) Serve(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go s.serve(conn)
	}
}

func (s *AudioSocket) serve(conn net.Conn) {
	owned := true
	defer func() {
		if owned {
			conn.Close()
		}
	}()
	var id string
	for {
		frame, err := ReadFrame(conn)
		if err != nil {
			s.Registry.End(id, "socket_closed")
			return
		}
		switch frame.Type {
		case typeUUID:
			if s.Hub != nil && s.Hub.Claim(frame.Payload, conn) {
				owned = false
				return
			}
			parsed, ok := callIDFromUUID(frame.Payload)
			if !ok {
				return
			}
			id = parsed
			s.Registry.Up(Call{ID: id, Direction: "inbound", State: "up"})
		case typeDTMF:
			continue
		case typeHangup:
			s.Registry.End(id, "hangup")
			return
		default:
			if !isAudio(frame.Type) || id == "" {
				continue
			}
			s.Metrics.Echoed.Add(1)
			if err := WriteFrame(conn, frame.Type, frame.Payload); err != nil {
				s.Registry.End(id, "write_failed")
				return
			}
		}
	}
}
