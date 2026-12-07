package main

import (
	"errors"
	"strings"
	"unicode"
)

// Destination rules mirrored by servers/voip/policy.rb. An empty allowlist is
// nobody and a "*" entry means any destination. Premium and Italian service
// codes are refused even when listed or when "*" is set.
func normalizeE164(value string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(value) {
		if r == '+' || unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	raw := b.String()
	if raw == "" || raw == "*" {
		return ""
	}
	if strings.HasPrefix(raw, "00") {
		raw = "+" + strings.TrimPrefix(raw, "00")
	}
	if strings.HasPrefix(raw, "0") {
		raw = "+39" + strings.TrimPrefix(raw, "0")
	}
	if len(raw) < 9 || len(raw) > 16 || !strings.HasPrefix(raw, "+") {
		return ""
	}
	for _, r := range raw[1:] {
		if r < '0' || r > '9' {
			return ""
		}
	}
	if raw[1] == '0' {
		return ""
	}
	return raw
}

func premiumNumber(e164 string) bool {
	national := strings.TrimPrefix(e164, "+")
	if strings.HasPrefix(e164, "+39") {
		national = strings.TrimPrefix(e164, "+39")
	}
	if strings.HasPrefix(national, "89") || strings.HasPrefix(national, "144") || strings.HasPrefix(national, "166") {
		return true
	}
	return len(national) == 3 && national[0] == '4'
}

func destinationAllowed(allowlist []string, number string) error {
	e164 := normalizeE164(number)
	if e164 == "" {
		return errors.New("invalid_number")
	}
	if premiumNumber(e164) {
		return errors.New("premium_blocked")
	}
	for _, item := range allowlist {
		if strings.TrimSpace(item) == "*" {
			return nil
		}
		if normalizeE164(item) == e164 {
			return nil
		}
	}
	return errors.New("not_allowlisted")
}
