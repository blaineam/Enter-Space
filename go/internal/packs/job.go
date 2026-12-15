package packs

import (
	"context"
	"sync"
)

// Job runs one scan at a time in the background; starting another cancels the
// first. The zero value is ready to use.
type Job struct {
	mu     sync.Mutex
	cancel context.CancelFunc
	gen    int
	done   chan struct{}
}

// Start runs fn in a goroutine with a context Stop can cancel. It returns once
// the previous scan has fully stopped, so two never write the same state.
func (j *Job) Start(fn func(ctx context.Context)) {
	j.Stop()
	j.mu.Lock()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	j.cancel, j.done = cancel, done
	j.gen++
	j.mu.Unlock()
	go func() {
		defer close(done)
		fn(ctx)
	}()
}

// Stop cancels the running scan and waits for it to end.
func (j *Job) Stop() {
	j.mu.Lock()
	cancel, done := j.cancel, j.done
	j.cancel, j.done = nil, nil
	j.mu.Unlock()
	if cancel != nil {
		cancel()
		<-done
	}
}

// Wait blocks until the current scan (if any) ends. For tests.
func (j *Job) Wait() {
	j.mu.Lock()
	done := j.done
	j.mu.Unlock()
	if done != nil {
		<-done
	}
}
