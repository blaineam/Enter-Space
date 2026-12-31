package rclone

import (
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"
)

// fetch gets address without following redirects.
func fetch(t *testing.T, method, address string, headers map[string]string) (*http.Response, string) {
	t.Helper()
	req, err := http.NewRequest(method, address, nil)
	if err != nil {
		t.Fatal(err)
	}
	for k, v := range headers {
		if k == "Host" {
			req.Host = v
			continue
		}
		req.Header.Set(k, v)
	}
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	body, _ := io.ReadAll(resp.Body)
	return resp, string(body)
}

func startTestPreview(t *testing.T, remote, file, player string) string {
	t.Helper()
	page, err := StartPreview(remote+":", file, player, "", "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(StopPreviews)
	return page
}

func TestPreviewServesTheFolder(t *testing.T) {
	dir := localRemote(t, "espreva")
	writeLocal(t, dir, "site/a page.html", "<p>page")
	writeLocal(t, dir, "site/sub/data.json", "{}")
	writeLocal(t, dir, "site/sub/index.html", "<p>sub")
	page := startTestPreview(t, "espreva", "/site/a page.html", "")

	resp, body := fetch(t, "GET", page, nil)
	if resp.StatusCode != 200 || body != "<p>page" || !strings.HasPrefix(resp.Header.Get("Content-Type"), "text/html") {
		t.Fatalf("page: %d %q %v", resp.StatusCode, body, resp.Header)
	}
	if csp := resp.Header.Get("Content-Security-Policy"); csp != "" {
		t.Errorf("the page's own folder must work like a website, got %q", csp)
	}
	base := page[:strings.LastIndex(page, "/")+1]
	if resp, body := fetch(t, "GET", base+"sub/data.json", nil); resp.StatusCode != 200 || body != "{}" {
		t.Errorf("a file below the page: %d %q", resp.StatusCode, body)
	}
	if resp, body := fetch(t, "GET", base+"sub/", nil); resp.StatusCode != 200 || body != "<p>sub" {
		t.Errorf("a folder's index page: %d %q", resp.StatusCode, body)
	}
	if resp, body := fetch(t, "GET", page, map[string]string{"Range": "bytes=1-2"}); resp.StatusCode != 206 || body != "p>" {
		t.Errorf("range: %d %q", resp.StatusCode, body)
	}
	if resp, _ := fetch(t, "GET", base, nil); resp.StatusCode != 404 {
		t.Errorf("a folder without an index page must not be listed: %d", resp.StatusCode)
	}
}

func TestPreviewKeepsTheRestApart(t *testing.T) {
	dir := localRemote(t, "esprevb")
	writeLocal(t, dir, "site/page.html", "<p>page")
	writeLocal(t, dir, "css/site.css", "p{}")
	writeLocal(t, dir, "site2/other.txt", "elsewhere")
	page := startTestPreview(t, "esprevb", "site/page.html", "")
	root := strings.TrimSuffix(page, "site/page.html")
	origin := root[:strings.Index(root[8:], "/")+8]

	for name, want := range map[string]string{"css/site.css": "p{}", "site2/other.txt": "elsewhere"} {
		resp, body := fetch(t, "GET", root+name, nil)
		to := resp.Header.Get("Location")
		if resp.StatusCode != 302 || strings.Contains(body, want) || to == "" || strings.HasPrefix(to, origin+"/") {
			t.Fatalf("%s must move to another origin: %d %q", name, resp.StatusCode, to)
		}
		resp, body = fetch(t, "GET", to, nil)
		if resp.StatusCode != 200 || body != want {
			t.Errorf("%s: %d %q", name, resp.StatusCode, body)
		}
		if !strings.HasPrefix(resp.Header.Get("Content-Security-Policy"), "sandbox ") || strings.Contains(resp.Header.Get("Content-Security-Policy"), "allow-same-origin") {
			t.Errorf("%s isn't sandboxed: %v", name, resp.Header)
		}
		if resp.Header.Get("Access-Control-Allow-Origin") != "" {
			t.Errorf("%s may be read by scripts", name)
		}
	}
	for _, path := range []string{"site/%2e%2e/css/site.css", "site/..%2f..%2fcss", "site/missing.html"} {
		if resp, _ := fetch(t, "GET", root+path, nil); resp.StatusCode != 404 {
			t.Errorf("%q: %d, want 404", path, resp.StatusCode)
		}
	}
	u, _ := url.Parse(page)
	for name, address := range map[string]string{
		"no key": origin + "/site/page.html", "wrong key": origin + "/" + strings.Repeat("0", 32) + "/site/page.html",
		"rc method": origin + "/config/dump", "remote path": origin + "/%5Besprevb:%5D/site/page.html",
	} {
		if resp, _ := fetch(t, "GET", address, nil); resp.StatusCode != 404 {
			t.Errorf("%s: %d, want 404", name, resp.StatusCode)
		}
	}
	if resp, _ := fetch(t, "POST", page, nil); resp.StatusCode != http.StatusMethodNotAllowed {
		t.Errorf("POST: %d", resp.StatusCode)
	}
	if resp, _ := fetch(t, "GET", page, map[string]string{"Host": "evil.example:" + u.Port()}); resp.StatusCode != http.StatusMisdirectedRequest {
		t.Errorf("another host name: %d", resp.StatusCode)
	}
}

func TestPreviewFlashPlayer(t *testing.T) {
	dir := localRemote(t, "esprevc")
	writeLocal(t, dir, "games/one.swf", "FWS")
	player := t.TempDir()
	writeLocal(t, player, "player.html", "<p>player")
	writeLocal(t, player, ".version", "4")
	page := startTestPreview(t, "esprevc", "games/one.swf", player)
	u, _ := url.Parse(page)
	if resp, body := fetch(t, "GET", page, nil); resp.StatusCode != 200 || body != "<p>player" {
		t.Fatalf("player: %d %q", resp.StatusCode, body)
	}
	swf := u.Query().Get("swf")
	if s, _ := url.Parse(swf); s.Host != u.Host {
		t.Fatalf("the player can't fetch %q from another origin", swf)
	}
	if resp, body := fetch(t, "GET", swf, nil); resp.StatusCode != 200 || body != "FWS" {
		t.Errorf("swf: %d %q", resp.StatusCode, body)
	}
	base := strings.Split(page, "player.html")[0]
	for _, name := range []string{".version", "..%2fplayer.html", ""} {
		if resp, _ := fetch(t, "GET", base+name, nil); resp.StatusCode != 404 {
			t.Errorf("player folder %q: %d", name, resp.StatusCode)
		}
	}
}

func TestPreviewRefusesOtherRemotes(t *testing.T) {
	for _, c := range [][2]string{
		{"/etc", "passwd"}, {":local:", "etc/passwd"}, {"", "x"}, {"name,opt=1:", "x"}, {"esprevd:folder", "x"},
		{"esprevd:", ""}, {"esprevd:", "../x"}, {"esprevd:", "a/../../x"},
	} {
		if page, err := StartPreview(c[0], c[1], "", "", ""); err == nil {
			t.Errorf("%q %q started at %s", c[0], c[1], page)
		}
	}
}

func TestPreviewClosesOldOnes(t *testing.T) {
	dir := localRemote(t, "espreve")
	writeLocal(t, dir, "p.html", "p")
	first := startTestPreview(t, "espreve", "p.html", "")
	for range previewsKept {
		startTestPreview(t, "espreve", "p.html", "")
	}
	if resp, err := (&http.Client{Timeout: 5 * time.Second}).Get(first); err == nil {
		_ = resp.Body.Close()
		t.Error("the oldest preview still answers")
	}
	if len(previews) != previewsKept {
		t.Errorf("%d previews kept", len(previews))
	}
}

// iOS takes listening sockets away from an app in the background.
func TestPreviewListensAgain(t *testing.T) {
	dir := localRemote(t, "esprevf")
	writeLocal(t, dir, "p.html", "p")
	page := startTestPreview(t, "esprevf", "p.html", "")
	l := previews[len(previews)-1].pages
	l.mu.Lock()
	_ = l.socket.Close()
	l.mu.Unlock()
	client := &http.Client{Timeout: time.Second, Transport: &http.Transport{DisableKeepAlives: true}}
	for deadline := time.Now().Add(10 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		if resp, err := client.Get(page); err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == 200 {
				return
			}
		}
		if time.Now().After(deadline) {
			t.Fatal("the preview never came back")
		}
	}
}

// Web pages in your storage open separately from the rest of the app.
func TestRCKeepsPagesOut(t *testing.T) {
	dir := localRemote(t, "esprevg")
	writeLocal(t, dir, "page.html", "<p>")
	writeLocal(t, dir, "clip.mp4", "v")
	base := startTestRC(t, "", "", "{}")
	origin := strings.TrimSuffix(base, "/")
	for name, headers := range map[string]map[string]string{
		"its own origin": {"Origin": origin}, "a sandboxed page": {"Origin": "null"},
		"the allowed origin": {"Origin": "http://localhost"}, "fetch metadata": {"Sec-Fetch-Site": "same-origin"},
	} {
		headers["Content-Type"] = "application/json"
		if resp, _ := fetch(t, "POST", base+"config/listremotes", headers); resp.StatusCode != http.StatusForbidden {
			t.Errorf("%s: %d, want 403", name, resp.StatusCode)
		}
	}
	rcClient{base: base}.ok(t, "config/listremotes", nil)
	if resp, _ := fetch(t, "GET", base+"%5Besprevg:%5D/page.html", nil); !strings.HasPrefix(resp.Header.Get("Content-Security-Policy"), "sandbox ") {
		t.Errorf("a page from the RC isn't sandboxed: %v", resp.Header)
	}
	if resp, _ := fetch(t, "GET", base+"%5Besprevg:%5D/clip.mp4", nil); resp.StatusCode != 200 || resp.Header.Get("Content-Security-Policy") != "" {
		t.Errorf("media must stay as it was: %d %v", resp.StatusCode, resp.Header)
	}
}
