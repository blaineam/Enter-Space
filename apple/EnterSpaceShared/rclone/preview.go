//go:build !slim
// +build !slim

package rclone

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"path"
	"strings"
	"sync"
	"time"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/lib/http/serve"
)

// Web pages in your storage open separately from the rest of the app.

const (
	previewsKept   = 3 // the newest; older ones are closed
	previewSandbox = "sandbox allow-scripts allow-forms allow-modals allow-popups allow-downloads"
)

type preview struct {
	key    string
	remote string // "name:"
	folder string // the page's folder in the remote, "" for the top
	player string // folder of the Flash player's files, or ""

	pages, assets *previewListener
}

var (
	previewMu sync.Mutex
	previews  []*preview
)

// StartPreview serves the page `file` of `remote` ("name:") and returns its
// address. With playerDir set, the address is that folder's player.html with
// `file` in its `swf` parameter. cert and key are the RC server's own pair;
// without them the preview is plain HTTP on loopback.
func StartPreview(remote string, file string, playerDir string, cert string, key string) (string, error) {
	file = strings.TrimPrefix(file, "/")
	if !strings.HasSuffix(remote, ":") || strings.HasPrefix(remote, ":") || strings.Contains(remote, ",") {
		return "", errors.New("preview: not the name of a remote")
	}
	if file == "" || !insideRemote(file) {
		return "", errors.New("preview: not a file in the remote")
	}
	random := make([]byte, 16)
	if _, err := rand.Read(random); err != nil {
		return "", err
	}
	p := &preview{key: hex.EncodeToString(random), remote: remote, player: playerDir}
	if p.folder = path.Dir(file); p.folder == "." {
		p.folder = ""
	}
	var tlsConfig *tls.Config
	if cert != "" && key != "" {
		pair, err := tls.LoadX509KeyPair(cert, key)
		if err != nil {
			return "", err
		}
		tlsConfig = &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS12}
	}
	var err error
	if p.assets, err = listenPreview(tlsConfig, p.serveAsset); err != nil {
		return "", err
	}
	if p.pages, err = listenPreview(tlsConfig, p.servePage); err != nil {
		p.assets.close()
		return "", err
	}

	previewMu.Lock()
	previews = append(previews, p)
	var old []*preview
	if n := len(previews) - previewsKept; n > 0 {
		old, previews = previews[:n:n], append([]*preview(nil), previews[n:]...)
	}
	previewMu.Unlock()
	for _, o := range old {
		o.close()
	}

	page := p.pages.base + p.path(file)
	if playerDir != "" {
		page = p.pages.base + "/" + p.key + "-player/player.html?swf=" + url.QueryEscape(page)
	}
	return page, nil
}

// StopPreviews closes every preview.
func StopPreviews() {
	previewMu.Lock()
	old := previews
	previews = nil
	previewMu.Unlock()
	for _, p := range old {
		p.close()
	}
}

func (p *preview) close() {
	p.pages.close()
	p.assets.close()
}

func (p *preview) path(file string) string {
	return (&url.URL{Path: "/" + p.key + "/" + file}).EscapedPath()
}

// insideRemote refuses names that walk out of where they start.
func insideRemote(name string) bool {
	for _, part := range strings.Split(name, "/") {
		if part == ".." || part == "." {
			return false
		}
	}
	return !strings.Contains(name, "\x00")
}

// requested returns the file a request names, or false.
func (p *preview) requested(r *http.Request) (string, bool) {
	name, ok := strings.CutPrefix(r.URL.Path, "/"+p.key+"/")
	if !ok || !insideRemote(name) {
		return "", false
	}
	if name == "" || strings.HasSuffix(name, "/") {
		name += "index.html"
	}
	return name, true
}

func (p *preview) servePage(w http.ResponseWriter, r *http.Request) {
	if name, ok := strings.CutPrefix(r.URL.Path, "/"+p.key+"-player/"); ok && p.player != "" {
		if name == "" || strings.ContainsAny(name, "/\\") || strings.HasPrefix(name, ".") {
			http.NotFound(w, r)
			return
		}
		http.ServeFile(w, r, path.Join(p.player, name))
		return
	}
	name, ok := p.requested(r)
	if !ok {
		http.NotFound(w, r)
		return
	}
	if p.folder != "" && !strings.HasPrefix(name, p.folder+"/") {
		http.Redirect(w, r, p.assets.base+p.path(name), http.StatusFound)
		return
	}
	p.serveFile(w, r, name)
}

func (p *preview) serveAsset(w http.ResponseWriter, r *http.Request) {
	name, ok := p.requested(r)
	if !ok {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Security-Policy", previewSandbox)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	p.serveFile(w, r, name)
}

func (p *preview) serveFile(w http.ResponseWriter, r *http.Request, name string) {
	ctx := r.Context()
	f, err := getFs(ctx, p.remote)
	var o fs.Object
	if err == nil {
		o, err = f.NewObject(ctx, name)
	}
	if err != nil {
		http.NotFound(w, r)
		return
	}
	// The editor reloads the page after a save.
	w.Header().Set("Cache-Control", "no-cache")
	serve.Object(w, r, o)
}

// previewListener is a loopback server that survives iOS taking its socket
// away while the app is in the background: it listens again on the same port.
type previewListener struct {
	base   string
	secure bool
	server *http.Server
	mu     sync.Mutex
	socket net.Listener
	closed bool
}

func listenPreview(tlsConfig *tls.Config, handler http.HandlerFunc) (*previewListener, error) {
	socket, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	addr := socket.Addr().String()
	l := &previewListener{socket: socket, base: "http://" + addr}
	if tlsConfig != nil {
		l.base, l.secure = "https://"+addr, true
	}
	l.server = &http.Server{
		TLSConfig:         tlsConfig,
		ReadHeaderTimeout: 15 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Host != addr {
				http.Error(w, "wrong host", http.StatusMisdirectedRequest)
				return
			}
			if r.Method != http.MethodGet && r.Method != http.MethodHead {
				http.Error(w, "read only", http.StatusMethodNotAllowed)
				return
			}
			handler(w, r)
		}),
	}
	go l.run(addr)
	return l, nil
}

func (l *previewListener) run(addr string) {
	for {
		l.mu.Lock()
		socket, closed := l.socket, l.closed
		l.mu.Unlock()
		if closed {
			return
		}
		if socket != nil {
			var err error
			if l.secure { // Serve fills in server.TLSConfig, so that can't tell
				err = l.server.ServeTLS(socket, "", "")
			} else {
				err = l.server.Serve(socket)
			}
			_ = socket.Close()
			fmt.Printf("[preview] listener stopped: %v\n", err)
		}
		time.Sleep(200 * time.Millisecond)
		next, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", addr)
		if err != nil {
			next = nil
			time.Sleep(800 * time.Millisecond)
		}
		l.mu.Lock()
		if l.closed && next != nil {
			_ = next.Close()
		}
		l.socket = next
		l.mu.Unlock()
	}
}

func (l *previewListener) close() {
	l.mu.Lock()
	l.closed = true
	l.mu.Unlock()
	_ = l.server.Close()
}
