package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
)

// Sign is the X-Voip-Signature value: sha256=HMAC-SHA256(token, timestamp+"."+body).
func Sign(token, timestamp string, body []byte) string {
	mac := hmac.New(sha256.New, []byte(token))
	_, _ = mac.Write([]byte(timestamp))
	_, _ = mac.Write([]byte{'.'})
	_, _ = mac.Write(body)
	return "sha256=" + hex.EncodeToString(mac.Sum(nil))
}
