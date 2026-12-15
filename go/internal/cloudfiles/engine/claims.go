package engine

import (
	"context"
	"sync"
	"time"
)

// Uploads can take hours, and Explorer's deletes, renames and folder
// openings must not wait for them. So changes claim only the paths they
// touch: a claim on a folder covers everything in it.
type claims struct {
	mu   sync.Mutex
	held map[string]int
	free chan struct{} // closed and replaced whenever a claim is released
	// pending are paths with a delete or rename Windows hasn't finished.
	pending map[string]time.Time
	// saving are originals an editor has moved aside while it saves.
	saving map[string]time.Time
}

func newClaims() *claims {
	return &claims{held: map[string]int{}, free: make(chan struct{}), pending: map[string]time.Time{}, saving: map[string]time.Time{}}
}

// Names are compared as Windows compares them.
func overlap(a, b string) bool {
	a, b = fold(a), fold(b)
	return under(a, b) || under(b, a)
}

func (c *claims) conflicts(rel string) bool {
	for h := range c.held {
		if overlap(rel, h) {
			return true
		}
	}
	return false
}

// acquire waits until none of the paths is in use, then claims them all.
func (c *claims) acquire(ctx context.Context, rels ...string) (release func(), err error) {
	for {
		c.mu.Lock()
		busy := false
		for _, r := range rels {
			busy = busy || c.conflicts(r)
		}
		if !busy {
			for _, r := range rels {
				c.held[r]++
			}
			c.mu.Unlock()
			return func() {
				c.mu.Lock()
				defer c.mu.Unlock()
				for _, r := range rels {
					if c.held[r]--; c.held[r] <= 0 {
						delete(c.held, r)
					}
				}
				close(c.free)
				c.free = make(chan struct{})
			}, nil
		}
		wait := c.free
		c.mu.Unlock()
		select {
		case <-wait:
		case <-ctx.Done():
			return nil, ErrBusy
		}
	}
}

// try claims rel only if it is free now.
func (c *claims) try(rel string) (release func(), ok bool) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	release, err := c.acquire(ctx, rel)
	return release, err == nil
}

// claimed reports whether someone else is changing rel or something in or
// around it.
func (c *claims) claimed(rel string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.conflicts(rel)
}

func (c *claims) set(m map[string]time.Time, until time.Time, rels ...string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, r := range rels {
		m[r] = until
	}
}

func (c *claims) clear(m map[string]time.Time, rels ...string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, r := range rels {
		delete(m, r)
	}
}

// isHeld reports whether rel, or a folder it is in, must be left alone for now.
func (c *claims) isHeld(now time.Time, rel string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	held := false
	for _, m := range []map[string]time.Time{c.pending, c.saving} {
		for h, until := range m {
			if !now.Before(until) {
				delete(m, h)
				continue
			}
			held = held || under(rel, h)
		}
	}
	return held
}
