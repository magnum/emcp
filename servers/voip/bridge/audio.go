package main

import (
	"encoding/binary"
	"os"
)

// writeTelephonyWav stores 8 kHz 16-bit mono PCM where Asterisk looks for wav.
func writeTelephonyWav(path string, pcm []byte) error {
	if len(pcm)%2 != 0 {
		pcm = pcm[:len(pcm)-1]
	}
	file, err := os.Create(path)
	if err != nil {
		return err
	}
	defer file.Close()
	header := make([]byte, 44)
	copy(header[0:], "RIFF")
	binary.LittleEndian.PutUint32(header[4:], uint32(36+len(pcm)))
	copy(header[8:], "WAVE")
	copy(header[12:], "fmt ")
	binary.LittleEndian.PutUint32(header[16:], 16)
	binary.LittleEndian.PutUint16(header[20:], 1)
	binary.LittleEndian.PutUint16(header[22:], 1)
	binary.LittleEndian.PutUint32(header[24:], 8000)
	binary.LittleEndian.PutUint32(header[28:], 16000)
	binary.LittleEndian.PutUint16(header[32:], 2)
	binary.LittleEndian.PutUint16(header[34:], 16)
	copy(header[36:], "data")
	binary.LittleEndian.PutUint32(header[40:], uint32(len(pcm)))
	if _, err := file.Write(header); err != nil {
		return err
	}
	_, err = file.Write(pcm)
	return err
}

// downsampleTo8k keeps 16-bit little-endian mono intelligible for a phone.
func downsampleTo8k(pcm []byte, rate int) []byte {
	if rate <= 8000 || len(pcm) < 2 {
		return append([]byte(nil), pcm...)
	}
	step := float64(rate) / 8000
	out := make([]byte, 0, int(float64(len(pcm)/2)/step)*2)
	var pos float64
	samples := len(pcm) / 2
	for int(pos) < samples {
		i := int(pos) * 2
		out = append(out, pcm[i], pcm[i+1])
		pos += step
	}
	return out
}
