package engine

import (
	"context"
	"errors"
	"io"
	"log"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/abcdlsj/gauge/internal/model"
	"github.com/abcdlsj/gauge/internal/providers"
	"github.com/abcdlsj/gauge/internal/store"
)

func TestBackoffDelay(t *testing.T) {
	base := 5 * time.Minute
	genericErr := errors.New("boom")

	if got := backoffDelay(base, 0, nil); got != base {
		t.Fatalf("nil err: got %v, want %v", got, base)
	}
	if got := backoffDelay(base, 3, providers.ErrNotConfigured); got != base {
		t.Fatalf("unconfigured: got %v, want %v", got, base)
	}
	if got := backoffDelay(base, 1, genericErr); got != base {
		t.Fatalf("fail 1: got %v, want %v", got, base)
	}
	if got := backoffDelay(base, 2, genericErr); got != 10*time.Minute {
		t.Fatalf("fail 2: got %v, want 10m", got)
	}
	if got := backoffDelay(base, 4, genericErr); got != 40*time.Minute {
		t.Fatalf("fail 4: got %v, want 40m", got)
	}
	if got := backoffDelay(base, 1, providers.ErrRateLimited); got != 10*time.Minute {
		t.Fatalf("rate limit 1: got %v, want 10m", got)
	}
	if got := backoffDelay(base, 3, providers.ErrRateLimited); got != 40*time.Minute {
		t.Fatalf("rate limit 3: got %v, want 40m", got)
	}
	if got := backoffDelay(base, 1, providers.ErrExpiredAuth); got < time.Hour {
		t.Fatalf("expired auth: got %v, want >= 1h", got)
	}
}

type stubProvider struct {
	name     string
	interval time.Duration
	calls    atomic.Int32
	err      error
}

func (s *stubProvider) Name() string            { return s.name }
func (s *stubProvider) Title() string           { return s.name }
func (s *stubProvider) Interval() time.Duration { return s.interval }
func (s *stubProvider) Collect(ctx context.Context, d *providers.Deps) ([]model.Snapshot, error) {
	s.calls.Add(1)
	if s.err != nil {
		return nil, s.err
	}
	return []model.Snapshot{{
		Provider: s.name,
		Metric:   "m",
		Label:    "M",
		Status:   model.StatusOK,
	}}, nil
}

func TestRefreshStale(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	key := make([]byte, 32)
	st, err := store.Open("file:"+filepath.Join(t.TempDir(), "engine.db")+"?_pragma=journal_mode(WAL)", key)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.InitSchema(ctx); err != nil {
		t.Fatal(err)
	}

	logger := log.New(io.Discard, "", 0)
	deps := providers.NewDeps(st, logger)

	stale := &stubProvider{name: "stale", interval: 5 * time.Minute}
	fresh := &stubProvider{name: "fresh", interval: 5 * time.Minute}
	paused := &stubProvider{name: "paused", interval: 5 * time.Minute, err: providers.ErrExpiredAuth}

	eng := New(st, deps, []providers.Provider{stale, fresh, paused}, logger)
	eng.mu.Lock()
	eng.runCtx = ctx
	eng.lastRun["stale"] = time.Now().Add(-10 * time.Minute)
	eng.prevStatus["stale"] = model.StatusOK
	eng.lastRun["fresh"] = time.Now().Add(-1 * time.Minute)
	eng.prevStatus["fresh"] = model.StatusOK
	eng.lastRun["paused"] = time.Now().Add(-2 * time.Hour)
	eng.prevStatus["paused"] = model.StatusExpiredAuth
	eng.mu.Unlock()

	eng.RefreshStale()

	deadline := time.Now().Add(2 * time.Second)
	for stale.calls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if stale.calls.Load() != 1 {
		t.Fatalf("stale calls = %d, want 1", stale.calls.Load())
	}
	if fresh.calls.Load() != 0 {
		t.Fatalf("fresh calls = %d, want 0", fresh.calls.Load())
	}
	if paused.calls.Load() != 0 {
		t.Fatalf("paused calls = %d, want 0", paused.calls.Load())
	}
}

type recoverableStub struct {
	stubProvider
	fresh atomic.Bool
}

func (r *recoverableStub) HasFreshCredentials(context.Context, *providers.Deps) bool {
	return r.fresh.Load()
}

func TestRefreshStaleRecoversFreshCredentials(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	key := make([]byte, 32)
	st, err := store.Open("file:"+filepath.Join(t.TempDir(), "engine.db")+"?_pragma=journal_mode(WAL)", key)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.InitSchema(ctx); err != nil {
		t.Fatal(err)
	}

	logger := log.New(io.Discard, "", 0)
	deps := providers.NewDeps(st, logger)

	rec := &recoverableStub{stubProvider: stubProvider{name: "colab", interval: 30 * time.Minute}}
	eng := New(st, deps, []providers.Provider{rec}, logger)
	eng.mu.Lock()
	eng.runCtx = ctx
	eng.lastRun["colab"] = time.Now().Add(-5 * time.Minute)
	eng.prevStatus["colab"] = model.StatusExpiredAuth
	eng.mu.Unlock()

	// Unchanged credentials stay paused.
	eng.RefreshStale()
	time.Sleep(40 * time.Millisecond)
	if rec.calls.Load() != 0 {
		t.Fatalf("calls with unchanged creds = %d, want 0", rec.calls.Load())
	}

	// Once credentials change, RefreshStale wakes it immediately even inside interval.
	rec.fresh.Store(true)
	eng.RefreshStale()
	deadline := time.Now().Add(2 * time.Second)
	for rec.calls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if rec.calls.Load() != 1 {
		t.Fatalf("calls after fresh creds = %d, want 1", rec.calls.Load())
	}

	// Unconfigured recoverable provider (e.g. offline IDE) also wakes when fresh credentials appear.
	rec2 := &recoverableStub{stubProvider: stubProvider{name: "antigravity", interval: 5 * time.Minute}}
	rec2.fresh.Store(true)
	eng2 := New(st, deps, []providers.Provider{rec2}, logger)
	eng2.mu.Lock()
	eng2.runCtx = ctx
	eng2.lastRun["antigravity"] = time.Now().Add(-1 * time.Minute)
	eng2.prevStatus["antigravity"] = model.StatusUnconfigured
	eng2.mu.Unlock()

	eng2.RefreshStale()
	deadline = time.Now().Add(2 * time.Second)
	for rec2.calls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if rec2.calls.Load() != 1 {
		t.Fatalf("unconfigured recoverable calls = %d, want 1", rec2.calls.Load())
	}
}

type flakyProvider struct {
	name      string
	failUntil int32
	failErr   error
	calls     atomic.Int32
}

func (f *flakyProvider) Name() string            { return f.name }
func (f *flakyProvider) Title() string           { return f.name }
func (f *flakyProvider) Interval() time.Duration { return 5 * time.Minute }
func (f *flakyProvider) Collect(ctx context.Context, d *providers.Deps) ([]model.Snapshot, error) {
	n := f.calls.Add(1)
	if n <= f.failUntil {
		return nil, f.failErr
	}
	return []model.Snapshot{{
		Provider: f.name,
		Metric:   "m",
		Label:    "M",
		Status:   model.StatusOK,
	}}, nil
}

func TestRunOnceRetriesTransientError(t *testing.T) {
	prevBackoff := retryBackoff
	retryBackoff = 5 * time.Millisecond
	defer func() { retryBackoff = prevBackoff }()

	ctx := context.Background()
	key := make([]byte, 32)
	st, err := store.Open("file:"+filepath.Join(t.TempDir(), "engine.db")+"?_pragma=journal_mode(WAL)", key)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.InitSchema(ctx); err != nil {
		t.Fatal(err)
	}

	logger := log.New(io.Discard, "", 0)
	deps := providers.NewDeps(st, logger)

	flaky := &flakyProvider{name: "flaky", failUntil: 1, failErr: io.EOF}
	expired := &flakyProvider{name: "expired", failUntil: 5, failErr: providers.ErrExpiredAuth}
	eng := New(st, deps, []providers.Provider{flaky, expired}, logger)

	run, err := eng.RunOnce(ctx, "flaky", false)
	if err != nil {
		t.Fatalf("flaky error = %v, want nil after retry", err)
	}
	if run.Status != model.StatusOK || flaky.calls.Load() != 2 {
		t.Fatalf("flaky run=%+v calls=%d, want ok and 2", run, flaky.calls.Load())
	}

	// Auth errors must not be retried.
	if _, err := eng.RunOnce(ctx, "expired", false); !errors.Is(err, providers.ErrExpiredAuth) {
		t.Fatalf("expired error = %v, want ErrExpiredAuth", err)
	}
	if expired.calls.Load() != 1 {
		t.Fatalf("expired calls = %d, want 1", expired.calls.Load())
	}

	// Manual refresh inside cooldown reports cooldown without pretending running.
	cdRun, err := eng.RunOnce(ctx, "flaky", true)
	if !errors.Is(err, ErrCooldown) {
		t.Fatalf("cooldown err = %v, want ErrCooldown", err)
	}
	if cdRun.Error != "cooldown" || cdRun.Status != model.StatusOK {
		t.Fatalf("cooldown run = %+v, want status=ok error=cooldown", cdRun)
	}
}

type blockingProvider struct {
	name    string
	started chan struct{}
	release chan struct{}
}

func (b *blockingProvider) Name() string            { return b.name }
func (b *blockingProvider) Title() string           { return b.name }
func (b *blockingProvider) Interval() time.Duration { return 5 * time.Minute }
func (b *blockingProvider) Collect(ctx context.Context, d *providers.Deps) ([]model.Snapshot, error) {
	close(b.started)
	<-b.release
	return []model.Snapshot{{Provider: b.name, Metric: "m", Label: "M", Status: model.StatusOK}}, nil
}

func TestOverviewReportsRefreshing(t *testing.T) {
	ctx := context.Background()
	key := make([]byte, 32)
	st, err := store.Open("file:"+filepath.Join(t.TempDir(), "engine.db")+"?_pragma=journal_mode(WAL)", key)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.InitSchema(ctx); err != nil {
		t.Fatal(err)
	}

	logger := log.New(io.Discard, "", 0)
	deps := providers.NewDeps(st, logger)
	bp := &blockingProvider{name: "slow", started: make(chan struct{}), release: make(chan struct{})}
	eng := New(st, deps, []providers.Provider{bp}, logger)

	done := make(chan struct{})
	go func() {
		_, _ = eng.RunOnce(ctx, "slow", false)
		close(done)
	}()

	<-bp.started
	ov, err := eng.Overview(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(ov.Refreshing) != 1 || ov.Refreshing[0] != "slow" {
		t.Fatalf("refreshing = %v, want [slow]", ov.Refreshing)
	}

	close(bp.release)
	<-done

	ov, err = eng.Overview(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(ov.Refreshing) != 0 {
		t.Fatalf("refreshing after done = %v, want empty", ov.Refreshing)
	}
}
