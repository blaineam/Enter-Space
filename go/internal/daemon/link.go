package daemon

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/blaineam/enter-space/go/internal/rcl"
	"github.com/blaineam/enter-space/go/internal/settings"
)

// postLink makes a public share link for a file or folder on a remote, like
// the Apple app's "Share link". It uses rclone's own public-link support, so
// only backends that have one answer. Reading your own account is free; the
// one-remote rule applies like everywhere else.
func (d *Daemon) postLink(w http.ResponseWriter, r *http.Request) {
	var body struct {
		FS     string `json:"fs"`   // "gdrive:"
		Path   string `json:"path"` // path inside it
		Expire string `json:"expire,omitempty"`
	}
	if err := readJSON(r, &body); err != nil {
		httpErr(w, http.StatusBadRequest, err.Error())
		return
	}
	fsName := strings.TrimSpace(body.FS)
	if fsName == "" || !strings.HasSuffix(fsName, ":") || strings.TrimSpace(body.Path) == "" {
		httpErr(w, http.StatusBadRequest, "choose a remote (like gdrive:) and the path of a file or folder")
		return
	}
	if d.store != nil {
		// The first account used is pinned as the free one; any other is paid.
		_, err := d.store.Update(func(s *settings.Settings) error { return d.claimInto(s, fsName) })
		var g gateError
		if errors.As(err, &g) {
			writePaywall(w, g.v)
			return
		}
		if err != nil {
			httpErr(w, http.StatusInternalServerError, err.Error())
			return
		}
	}
	ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
	defer cancel()
	in := rcl.Params{"fs": fsName, "remote": strings.Trim(body.Path, "/")}
	if body.Expire != "" {
		in["expire"] = body.Expire
	}
	out, err := d.rc.Call(ctx, "operations/publiclink", in)
	if err != nil {
		httpErr(w, http.StatusBadRequest, "This account can't make a public link for that: "+err.Error())
		return
	}
	url, _ := out["url"].(string)
	if url == "" {
		httpErr(w, http.StatusBadRequest, "This account didn't return a link.")
		return
	}
	writeJSON(w, map[string]string{"url": url})
}
