package main

import (
	"context"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
)

const (
	defaultVideoCleanupConcurrency = 2
	maxVideoCleanupConcurrency     = 4
)

// Lock order is pathname -> I/O slot -> videoVersionLock. The pathname lease
// includes rollback, so another deletion or upload cannot publish over a file
// whose original version is still being restored. Waiters never own I/O slots.
type videoCleanupScheduler struct {
	slots chan struct{}
	mu    sync.Mutex
	paths map[string]*videoCleanupPath
}

type videoCleanupPath struct {
	token chan struct{}
	users int // owner plus waiters, including those waiting for an I/O slot
}

var videoCleanup = newVideoCleanupScheduler(defaultVideoCleanupConcurrency)

func newVideoCleanupScheduler(limit int) *videoCleanupScheduler {
	if limit < 1 || limit > maxVideoCleanupConcurrency {
		panic("invalid video cleanup concurrency")
	}
	return &videoCleanupScheduler{slots: make(chan struct{}, limit), paths: make(map[string]*videoCleanupPath)}
}

func parseVideoCleanupConcurrency(value string) (int, error) {
	value = strings.TrimSpace(value)
	if value == "" {
		return defaultVideoCleanupConcurrency, nil
	}
	limit, err := strconv.Atoi(value)
	if err != nil || limit < 1 || limit > maxVideoCleanupConcurrency {
		return defaultVideoCleanupConcurrency, fmt.Errorf("VIDEO_CLEANUP_CONCURRENCY must be between 1 and %d", maxVideoCleanupConcurrency)
	}
	return limit, nil
}

// Acquire before opening a video or staging any filesystem changes. Both kinds
// of wait are cancellable, including the race between cancellation and admission.
func (s *videoCleanupScheduler) acquireDelete(ctx context.Context, root, name string) (func(), error) {
	unlock, err := s.acquirePath(ctx, root, name)
	if err != nil {
		return nil, err
	}
	release, err := s.acquireIO(ctx)
	if err != nil {
		unlock()
		return nil, err
	}
	return func() {
		release()
		unlock()
	}, nil
}

// Explicit full-file HEAD proofs share this bound with deletion transactions.
// Do not acquire another slot from a digest or rollback: they run inside the
// admitted transaction. Startup recovery runs before HTTP requests are served.
func (s *videoCleanupScheduler) acquireIO(ctx context.Context) (func(), error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	select {
	case s.slots <- struct{}{}:
		if err := ctx.Err(); err != nil {
			<-s.slots
			return nil, err
		}
		return func() { <-s.slots }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// Uploads take only the pathname lease, immediately before atomic publication.
// References include waiters and are removed on cancellation as well as release,
// so the table does not retain every filename ever cleaned or uploaded.
func (s *videoCleanupScheduler) acquirePath(ctx context.Context, root, name string) (func(), error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	key, err := filepath.Abs(filepath.Join(root, name))
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	path := s.paths[key]
	if path == nil {
		path = &videoCleanupPath{token: make(chan struct{}, 1)}
		s.paths[key] = path
	}
	path.users++
	s.mu.Unlock()
	dropReference := func() {
		s.mu.Lock()
		path.users--
		if path.users == 0 {
			delete(s.paths, key)
		}
		s.mu.Unlock()
	}
	select {
	case path.token <- struct{}{}:
		unlock := func() {
			<-path.token
			dropReference()
		}
		if err := ctx.Err(); err != nil {
			unlock()
			return nil, err
		}
		return unlock, nil
	case <-ctx.Done():
		dropReference()
		return nil, ctx.Err()
	}
}
