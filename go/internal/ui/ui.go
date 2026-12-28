// Package ui serves the settings window's static files, embedded in the
// binary.
package ui

import (
	"io/fs"
	"net/http"
	"regexp"

	"github.com/blaineam/enter-space/go/internal/license"
)

// playFiles is everything the Google Play edition serves. With the `play`
// build tag nothing else is even in the binary (see embed_play.go).
var playFiles = map[string]bool{
	"/app.js": true, "/play.js": true, "/style.css": true, "/icon.png": true, "/licenses.txt": true,
}

var (
	fullOnly = regexp.MustCompile(`(?s)[ \t]*<!--full-->.*?<!--/full-->\n?`)
	playOnly = regexp.MustCompile(`(?s)[ \t]*<!--play\n(.*?)[ \t]*play-->\n?`)
)

// playPage turns index.html into the Play edition's page: parts between
// <!--full--> and <!--/full--> are dropped, and <!--play … play--> parts,
// which every other edition ignores as comments, are switched on.
func playPage(page []byte) []byte {
	return playOnly.ReplaceAll(fullOnly.ReplaceAll(page, nil), []byte("$1"))
}

// Handler serves the UI.
func Handler() http.Handler {
	sub, err := fs.Sub(files, "web")
	if err != nil {
		panic(err)
	}
	static := http.FileServer(http.FS(sub))
	if !license.NoPurchases() {
		return static
	}
	page, err := fs.ReadFile(sub, "index.html")
	if err != nil {
		panic(err)
	}
	page = playPage(page)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/":
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = w.Write(page)
		case playFiles[r.URL.Path]:
			static.ServeHTTP(w, r)
		default:
			http.NotFound(w, r)
		}
	})
}
