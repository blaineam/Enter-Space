package daemon

import (
	"context"
	"errors"
	"testing"

	"github.com/blaineam/enter-space/go/internal/license"
	"github.com/blaineam/enter-space/go/internal/rcl"
)

type linkCaller struct {
	got rcl.Params
	err error
}

func (c *linkCaller) Call(_ context.Context, m string, in rcl.Params) (rcl.Params, error) {
	if m != "operations/publiclink" {
		return nil, errors.New("unexpected " + m)
	}
	c.got = in
	return rcl.Params{"url": "https://example.test/s/abc"}, c.err
}

func TestPublicLink(t *testing.T) {
	d, priv := freeDaemon(t)
	c := &linkCaller{}
	d.rc = c
	// The free account gets links, and a bad request is refused plainly.
	if code, out := post(d.postLink, `{"fs":"gdrive:","path":"/Docs/a.txt"}`); code != 200 || out["url"] != "https://example.test/s/abc" {
		t.Fatalf("free account link: %d %v", code, out)
	}
	if c.got["remote"] != "Docs/a.txt" || c.got["fs"] != "gdrive:" {
		t.Fatalf("params %v", c.got)
	}
	if code, _ := post(d.postLink, `{"fs":"gdrive","path":"a"}`); code != 400 {
		t.Fatalf("missing colon: %d", code)
	}
	if code, _ := post(d.postLink, `{"fs":"gdrive:","path":""}`); code != 400 {
		t.Fatalf("empty path: %d", code)
	}
	// A second account is the paywall until the licence has more remotes.
	if code, out := post(d.postLink, `{"fs":"dbx:","path":"a"}`); code != 402 || out["feature"] != string(license.FeatureRemotes) {
		t.Fatalf("second account: %d %v", code, out)
	}
	grant(t, d, priv, license.FeatureRemotes)
	if code, _ := post(d.postLink, `{"fs":"dbx:","path":"a"}`); code != 200 {
		t.Fatalf("paid second account: %d", code)
	}
	// A backend without public links says so.
	c.err = errors.New("optional feature not implemented")
	if code, out := post(d.postLink, `{"fs":"dbx:","path":"a"}`); code != 400 || out["error"] == nil {
		t.Fatalf("unsupported: %d %v", code, out)
	}
}
