package ui

import (
	"io"
	"net/http/httptest"
	"strings"
	"testing"
)

// The license list is served from Settings > About on every platform, so it
// must be embedded and must carry rclone's copyright and permission notice.
func TestLicensesServed(t *testing.T) {
	srv := httptest.NewServer(Handler())
	defer srv.Close()
	resp, err := srv.Client().Get(srv.URL + "/licenses.txt")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	b, _ := io.ReadAll(resp.Body)
	text := string(b)
	for _, want := range []string{"github.com/rclone/rclone", "Nick Craig-Wood", "Permission is hereby granted, free of charge", "Manifest fingerprint"} {
		if !strings.Contains(text, want) {
			t.Errorf("licenses.txt is missing %q", want)
		}
	}
}
