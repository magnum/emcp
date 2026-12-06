package main

import "testing"

func TestSignMatchesRailsFixture(t *testing.T) {
	body := []byte(`{"eventId":"evt-1","type":"call.started"}`)
	got := Sign("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "1700000000", body)
	want := "sha256=043b358c0ce68c3e0b4be5444219098f23646fb8c5df7f10f5ceaf9776bc68ce"
	if got != want {
		t.Fatalf("%s", got)
	}
}
