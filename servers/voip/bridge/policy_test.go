package main

import "testing"

func TestNormalizeAndPremium(t *testing.T) {
	if got := normalizeE164("00 39 000 000 0000"); got != "+390000000000" {
		t.Fatal(got)
	}
	if normalizeE164("*") != "" || normalizeE164("390000000000") != "" {
		t.Fatal("star and bare digits are not destinations")
	}
	if !premiumNumber("+398921234567") || !premiumNumber("+39455") || premiumNumber("+390000000000") {
		t.Fatal("premium classification")
	}
	if err := destinationAllowed([]string{"+390000000000"}, "+390000000001"); err == nil || err.Error() != "not_allowlisted" {
		t.Fatal(err)
	}
	if err := destinationAllowed(nil, "+390000000000"); err == nil {
		t.Fatal("an empty allowlist is nobody")
	}
	if err := destinationAllowed([]string{"+398921234567"}, "+398921234567"); err == nil || err.Error() != "premium_blocked" {
		t.Fatal(err)
	}
}

func TestDestinationAllowedStar(t *testing.T) {
	if err := destinationAllowed([]string{" * "}, "+393355495324"); err != nil {
		t.Fatal(err)
	}
	if err := destinationAllowed([]string{"*"}, "+14155550123"); err != nil {
		t.Fatal(err)
	}
	if err := destinationAllowed([]string{"*"}, "+398921234567"); err == nil || err.Error() != "premium_blocked" {
		t.Fatal(err)
	}
	if err := destinationAllowed([]string{"*"}, "3355495324"); err == nil || err.Error() != "invalid_number" {
		t.Fatal(err)
	}
}
