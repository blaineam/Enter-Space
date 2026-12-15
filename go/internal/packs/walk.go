// Package packs holds the logic behind the paid libraries and tools (Doppel,
// Space Inspector, Photos, Music, Theater). Everything works through rclone's
// rc calls, so it runs over any storage the free core can reach, and tests fake
// the Caller.
package packs

import (
	"context"
	"encoding/json"
	"fmt"
	"path"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/blaineam/enter-space/go/internal/rcl"
)

// Entry is one listed file or folder.
type Entry struct {
	Path    string            `json:"Path"`
	Name    string            `json:"Name"`
	Size    int64             `json:"Size"`
	ModTime time.Time         `json:"ModTime"`
	IsDir   bool              `json:"IsDir"`
	Hashes  map[string]string `json:"Hashes,omitempty"`
}

// ListDir lists one folder (not recursive). Hashes come along only when the
// backend has them natively; nothing is downloaded.
func ListDir(ctx context.Context, c rcl.Caller, fsName, dir string, hashes bool) ([]Entry, error) {
	opt := rcl.Params{"noMimeType": true}
	if hashes {
		opt["showHash"] = true
	}
	out, err := c.Call(ctx, "operations/list", rcl.Params{"fs": fsName, "remote": dir, "opt": opt})
	if err != nil {
		return nil, err
	}
	raw, _ := json.Marshal(out["list"])
	var items []Entry
	if err := json.Unmarshal(raw, &items); err != nil {
		return nil, fmt.Errorf("unreadable listing: %w", err)
	}
	return items, nil
}

// walkWorkers is how many folders are listed at once. Cloud listings are
// mostly waiting on the network, so a few in flight cut a big library's scan
// time a lot without hammering the service.
const walkWorkers = 6

// Walk visits every folder under root, a folder always before its children.
// visit gets the folder's own path and its direct entries; calls are serialized,
// so it needs no locking of its own. A folder that cannot be read is reported
// through onErr (and skipped) so one bad folder never ends a scan; a nil onErr
// ignores it. Returning an error from visit stops the walk.
func Walk(ctx context.Context, c rcl.Caller, fsName, root string, hashes bool, visit func(dir string, entries []Entry) error, onErr func(dir string, err error)) error {
	var (
		mu     sync.Mutex
		cond   = sync.NewCond(&mu)
		stack  = []string{strings.Trim(root, "/")}
		active int
		stop   error
		wg     sync.WaitGroup
	)
	defer context.AfterFunc(ctx, func() { mu.Lock(); cond.Broadcast(); mu.Unlock() })()
	worker := func() {
		defer wg.Done()
		for {
			mu.Lock()
			for len(stack) == 0 && active > 0 && stop == nil && ctx.Err() == nil {
				cond.Wait()
			}
			if stop != nil || ctx.Err() != nil || len(stack) == 0 {
				cond.Broadcast()
				mu.Unlock()
				return
			}
			dir := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			active++
			mu.Unlock()

			items, err := ListDir(ctx, c, fsName, dir, hashes)

			mu.Lock()
			active--
			switch {
			case err != nil:
				if ctx.Err() == nil && onErr != nil {
					onErr(dir, err)
				}
			case stop == nil:
				for i := range items {
					if items[i].Path == "" {
						items[i].Path = path.Join(dir, items[i].Name)
					}
				}
				if verr := visit(dir, items); verr != nil {
					stop = verr
				} else {
					subs := []string{}
					for _, e := range items {
						if e.IsDir {
							subs = append(subs, e.Path)
						}
					}
					sort.Sort(sort.Reverse(sort.StringSlice(subs)))
					stack = append(stack, subs...)
				}
			}
			cond.Broadcast()
			mu.Unlock()
		}
	}
	for i := 0; i < walkWorkers; i++ {
		wg.Add(1)
		go worker()
	}
	wg.Wait()
	if stop != nil {
		return stop
	}
	return ctx.Err()
}

// Each runs fn over items with up to n at a time and stops at the first context
// error. fn handles its own errors; Each only schedules.
func Each[T any](ctx context.Context, n int, items []T, fn func(i int, it T)) error {
	var wg sync.WaitGroup
	ch := make(chan int)
	for w := 0; w < n; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range ch {
				fn(i, items[i])
			}
		}()
	}
	for i := range items {
		if ctx.Err() != nil {
			break
		}
		ch <- i
	}
	close(ch)
	wg.Wait()
	return ctx.Err()
}

// Within reports whether p is root or lies under it (both slash paths, no
// leading slash). It is how deletes are kept inside the folder that was scanned.
func Within(root, p string) bool {
	root, p = strings.Trim(root, "/"), strings.Trim(p, "/")
	if strings.Contains("/"+p+"/", "/../") || strings.Contains("/"+p+"/", "/./") {
		return false
	}
	return root == "" || p == root || strings.HasPrefix(p, root+"/")
}

// Delete removes one file or folder through rclone. Backends with a trash
// (Drive, OneDrive…) keep it there; the others delete for good.
func Delete(ctx context.Context, c rcl.Caller, fsName, p string, isDir bool) error {
	method := "operations/deletefile"
	if isDir {
		method = "operations/purge"
	}
	_, err := c.Call(ctx, method, rcl.Params{"fs": fsName, "remote": p})
	return err
}
