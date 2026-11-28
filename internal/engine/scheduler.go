package engine

import (
	"context"
	"errors"
	"io"
	"log"
	"math/rand/v2"
	"net"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/abcdlsj/gauge/internal/model"
	"github.com/abcdlsj/gauge/internal/providers"
	"github.com/abcdlsj/gauge/internal/store"
)

// Errors surfaced to the HTTP layer.
var (
	ErrCooldown        = errors.New("refresh cooldown active")
	ErrUnknownProvider = errors.New("unknown provider")
)

// manualCooldown keeps repeated clicks from hammering upstream APIs.
const manualCooldown = 60 * time.Second

// browserCookieCheckInterval is how often a paused browser-cookie collector
// checks Chrome's local cookie DB for a rotated session. Unchanged cookies
// short-circuit locally without hitting upstream.
const browserCookieCheckInterval = 10 * time.Minute

// retryBackoff is the pause before retrying a transient transport failure once.
// Tests lower it so unit tests finish without sleeping.
var retryBackoff = 1500 * time.Millisecond

// Engine owns the provider loops, the run bookkeeping and the alert hook.
type Engine struct {
	store     *store.Store
	deps      *providers.Deps
	providers []providers.Provider
	log       *log.Logger

	mu         sync.Mutex
	runCtx     context.Context
	lastRun    map[string]time.Time
	inFlight   map[string]bool
	prevStatus map[string]string // provider -> last observed run status
	failures   map[string]int    // provider -> consecutive non-unconfigured failures
	started    time.Time
}

// New wires an engine around the given store and provider list.
func New(st *store.Store, deps *providers.Deps, list []providers.Provider, logger *log.Logger) *Engine {
	return &Engine{
		store:      st,
		deps:       deps,
		providers:  list,
		log:        logger,
		lastRun:    make(map[string]time.Time),
		inFlight:   make(map[string]bool),
		prevStatus: make(map[string]string),
		failures:   make(map[string]int),
		started:    time.Now(),
	}
}

// ProviderMeta is the static description of a provider for the dashboard.
type ProviderMeta struct {
	Name            string `json:"name"`
	Title           string `json:"title"`
	IntervalSeconds int    `json:"interval_seconds"`
}

// Overview is the single payload the frontend polls.
type Overview struct {
	GeneratedAt time.Time            `json:"generated_at"`
	StartedAt   time.Time            `json:"started_at"`
	Providers   []ProviderMeta       `json:"providers"`
	Quotas      []model.Snapshot     `json:"quotas"`
	Runs        []model.RunState     `json:"runs"`
	Events      []model.Event        `json:"events"`
	Accounts    []model.Account      `json:"accounts"`
	Settings    map[string]bool      `json:"settings"`
	Sources     map[string]string    `json:"sources,omitempty"`
	Cooldown    map[string]time.Time `json:"cooldown"`
	Refreshing  []string             `json:"refreshing,omitempty"`
	// Layout is the subscription groups and their cards, in the user's
	// order, with the visibility the menu bar and the overview apply.
	Layout []LayoutGroup `json:"layout"`
}

// Start launches one goroutine per provider. Each loop collects immediately,
// then sleeps for its interval plus a small jitter.
func (e *Engine) Start(ctx context.Context) {
	e.mu.Lock()
	e.runCtx = ctx
	e.mu.Unlock()
	e.hydrate(ctx)
	for _, p := range e.providers {
		go e.loop(ctx, p)
	}
}

// Trigger schedules an immediate background collection for the named providers
// (or all providers when names is empty). It is a no-op before Start is called,
// which keeps offline HTTP tests from hitting upstream networks.
func (e *Engine) Trigger(names ...string) {
	e.mu.Lock()
	ctx := e.runCtx
	e.mu.Unlock()
	if ctx == nil || ctx.Err() != nil {
		return
	}
	if len(names) == 0 {
		for _, p := range e.providers {
			name := p.Name()
			go func() { _, _ = e.RunOnce(ctx, name, false) }()
		}
		return
	}
	seen := make(map[string]bool, len(names))
	for _, name := range names {
		if seen[name] {
			continue
		}
		seen[name] = true
		n := name
		go func() { _, _ = e.RunOnce(ctx, n, false) }()
	}
}

// hydrate restores the last run timestamps so the cooldown survives restarts.
func (e *Engine) hydrate(ctx context.Context) {
	runs, err := e.store.Runs(ctx)
	if err != nil {
		e.log.Printf("engine: load runs: %v", err)
		return
	}
	for _, r := range runs {
		if r.LastRun != nil {
			e.lastRun[r.Provider] = *r.LastRun
		}
		e.prevStatus[r.Provider] = r.Status
	}
}

func (e *Engine) loop(ctx context.Context, p providers.Provider) {
	delay := time.Duration(0)
	for {
		if delay > 0 {
			select {
			case <-ctx.Done():
				return
			case <-time.After(delay):
			}
		}
		if ctx.Err() != nil {
			return
		}
		_, err := e.RunOnce(ctx, p.Name(), false)
		if err != nil && !errors.Is(err, ErrCooldown) {
			e.log.Printf("[%s] collect: %v", p.Name(), err)
		}
		interval := e.deps.IntervalOverride(ctx, p.Name(), p.Interval())
		base := e.nextInterval(ctx, p, interval, err)
		delay = base + jitterFor(p.Name(), base)
	}
}

// nextInterval applies capped exponential backoff on repeated failures,
// rate limits, and expired credentials so a broken source never hammers upstream.
func (e *Engine) nextInterval(ctx context.Context, p providers.Provider, base time.Duration, err error) time.Duration {
	if err == nil || errors.Is(err, providers.ErrNotConfigured) || errors.Is(err, ErrCooldown) {
		return base
	}
	e.mu.Lock()
	fails := e.failures[p.Name()]
	e.mu.Unlock()
	return e.nextDelay(ctx, p, base, fails, err)
}

func (e *Engine) nextDelay(ctx context.Context, p providers.Provider, base time.Duration, failures int, err error) time.Duration {
	if errors.Is(err, providers.ErrExpiredAuth) && e.deps.UsesBrowserCookies(ctx) {
		if _, ok := p.(providers.Recoverable); ok {
			// Local cookie fingerprint check only; upstream is not called until
			// Chrome rotates the session cookie.
			return min(base, browserCookieCheckInterval)
		}
	}
	return backoffDelay(base, failures, err)
}

func backoffDelay(base time.Duration, failures int, err error) time.Duration {
	if err == nil || errors.Is(err, providers.ErrNotConfigured) || errors.Is(err, ErrCooldown) {
		return base
	}
	if failures < 1 {
		failures = 1
	}
	switch {
	case errors.Is(err, providers.ErrExpiredAuth):
		d := base * 6
		if d < time.Hour {
			d = time.Hour
		}
		if cap := max(base, 6*time.Hour); d > cap {
			d = cap
		}
		return d
	case errors.Is(err, providers.ErrRateLimited):
		shift := min(failures, 3) // 2x, 4x, 8x
		d := base << shift
		if cap := max(base, 6*time.Hour); d > cap {
			d = cap
		}
		return d
	default:
		shift := min(failures-1, 3) // 1x, 2x, 4x, 8x
		d := base << shift
		if cap := max(base, 2*time.Hour); d > cap {
			d = cap
		}
		return d
	}
}

// RefreshStale triggers a background collection for any active provider whose
// last run is older than its configured interval (for example after macOS wakes
// from sleep), or whose expired browser-cookie session now sees a rotated cookie.
// Unconfigured and still-expired providers are skipped.
func (e *Engine) RefreshStale() {
	e.mu.Lock()
	ctx := e.runCtx
	e.mu.Unlock()
	if ctx == nil || ctx.Err() != nil {
		return
	}
	// Strip the monotonic reading so macOS sleep time counts toward elapsed
	// time; mach_absolute_time pauses while the machine is asleep.
	now := time.Now().Round(0)
	for _, p := range e.providers {
		name := p.Name()
		interval := e.deps.IntervalOverride(ctx, name, p.Interval())

		e.mu.Lock()
		inFlight := e.inFlight[name]
		status := e.prevStatus[name]
		last, hasLast := e.lastRun[name]
		e.mu.Unlock()

		if inFlight || !hasLast {
			continue
		}
		if status == model.StatusUnconfigured {
			continue
		}
		if status == model.StatusExpiredAuth {
			if rec, ok := p.(providers.Recoverable); ok && rec.HasFreshCredentials(ctx, e.deps) {
				go func(n string) { _, _ = e.RunOnce(ctx, n, false) }(name)
			}
			continue
		}
		if now.Sub(last.Round(0)) >= interval {
			go func(n string) { _, _ = e.RunOnce(ctx, n, false) }(name)
		}
	}
}

// jitterFor desynchronises polling. Colab gets the wider 1–5 minute window the
// upstream endpoint expects; everything else drifts by up to 5%.
func jitterFor(name string, interval time.Duration) time.Duration {
	if name == "colab" {
		return time.Minute + time.Duration(rand.Int64N(int64(4*time.Minute)))
	}
	spread := interval / 20
	if spread <= 0 {
		return 0
	}
	return time.Duration(rand.Int64N(int64(spread)))
}

// RunOnce collects one provider. Manual calls respect the cooldown; scheduled
// calls bypass it. The returned RunState reflects the attempt.
func (e *Engine) RunOnce(ctx context.Context, name string, manual bool) (model.RunState, error) {
	prov, ok := e.find(name)
	if !ok {
		return model.RunState{Provider: name, Status: model.StatusError, Error: ErrUnknownProvider.Error()}, ErrUnknownProvider
	}

	e.mu.Lock()
	if e.inFlight[name] {
		e.mu.Unlock()
		return model.RunState{Provider: name, Status: model.StatusRunning}, ErrCooldown
	}
	if manual {
		if last, ok := e.lastRun[name]; ok && time.Now().Round(0).Sub(last.Round(0)) < manualCooldown {
			prev := e.prevStatus[name]
			e.mu.Unlock()
			return model.RunState{Provider: name, Status: prev, Error: "cooldown"}, ErrCooldown
		}
	}
	e.inFlight[name] = true
	e.lastRun[name] = time.Now()
	e.mu.Unlock()

	defer func() {
		e.mu.Lock()
		delete(e.inFlight, name)
		e.mu.Unlock()
	}()

	started := time.Now()
	runs := model.RunState{Provider: name, Status: model.StatusRunning, LastRun: &started}
	next := started.Add(e.deps.IntervalOverride(ctx, name, prov.Interval()))
	runs.NextRun = &next
	_ = e.store.PutRun(ctx, runs)

	snaps, err := e.collectWithRetry(ctx, prov, manual)
	duration := time.Since(started)

	finished := time.Now()
	runs.LastRun = &finished
	runs.DurationMS = duration.Milliseconds()

	e.mu.Lock()
	if err == nil || errors.Is(err, providers.ErrNotConfigured) {
		e.failures[name] = 0
	} else {
		e.failures[name]++
	}
	fails := e.failures[name]
	e.mu.Unlock()

	baseInterval := e.deps.IntervalOverride(ctx, name, prov.Interval())
	next = finished.Add(e.nextDelay(ctx, prov, baseInterval, fails, err))
	runs.NextRun = &next

	if err != nil {
		runs.Status = classify(err)
		runs.Error = err.Error()
		// A missing credential leaves old readings intact; they are simply
		// stale. Hard failures flag the stored rows so the UI cannot mistake
		// them for current numbers.
		if runs.Status != model.StatusUnconfigured {
			_ = e.store.MarkProviderStatus(ctx, name, runs.Status)
		}
	} else {
		runs.Status = model.StatusOK
		runs.Error = ""
		for i := range snaps {
			if snaps[i].UpdatedAt.IsZero() {
				snaps[i].UpdatedAt = finished
			}
			if snaps[i].Status == "" {
				snaps[i].Status = model.StatusOK
			}
		}
		if err := e.store.PutSnapshots(ctx, name, snaps); err != nil {
			runs.Status = model.StatusError
			runs.Error = err.Error()
			e.log.Printf("[%s] persist snapshots: %v", name, err)
		}
	}

	_ = e.store.PutRun(ctx, runs)
	e.observeStatus(ctx, name, runs, snaps)
	return runs, err
}

// observeStatus emits an activity event (and a webhook, when configured) only
// when a provider's state actually changes, so the log stays readable.
func (e *Engine) observeStatus(ctx context.Context, name string, run model.RunState, snaps []model.Snapshot) {
	e.mu.Lock()
	prev, known := e.prevStatus[name]
	e.prevStatus[name] = run.Status
	e.mu.Unlock()

	if !known || prev == run.Status {
		return
	}
	level := "info"
	message := ""
	switch run.Status {
	case model.StatusOK:
		level = "info"
		message = "recovered"
	case model.StatusUnconfigured:
		level = "info"
		message = "waiting for credentials"
	case model.StatusExpiredAuth:
		if prov, ok := e.find(name); ok && e.deps.UsesBrowserCookies(ctx) {
			if _, rec := prov.(providers.Recoverable); rec {
				level = "info"
				message = "Chrome session paused; will refresh automatically"
				break
			}
		}
		level = "error"
		message = "credentials rejected, update them in settings"
	default:
		level = "error"
		message = run.Error
	}
	if message == "" {
		message = run.Status
	}
	_ = e.store.AddEvent(ctx, name, level, message)
	if level == "error" {
		e.notifyWebhook(ctx, name, message)
	}

	for _, sn := range snaps {
		if sn.Status == model.StatusWarning {
			_ = e.store.AddEvent(ctx, name, "warning", sn.Label+" is running low")
			e.notifyWebhook(ctx, name, sn.Label+" is running low")
			break
		}
	}
}

// collectWithRetry runs a provider once and retries one time on a transient
// transport or 5xx error, so a brief proxy hiccup does not flip cards stale for
// an entire polling interval.
func (e *Engine) collectWithRetry(ctx context.Context, prov providers.Provider, manual bool) ([]model.Snapshot, error) {
	attempt := func() ([]model.Snapshot, error) {
		runCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		if manual {
			runCtx = providers.WithManualRefresh(runCtx)
		}
		return prov.Collect(runCtx, e.deps)
	}
	snaps, err := attempt()
	if err == nil || ctx.Err() != nil || !isTransientError(err) {
		return snaps, err
	}
	select {
	case <-ctx.Done():
		return nil, err
	case <-time.After(retryBackoff):
	}
	return attempt()
}

// isTransientError matches network glitches and upstream 5xx replies that are
// safe to retry once immediately.
func isTransientError(err error) bool {
	if err == nil ||
		errors.Is(err, providers.ErrNotConfigured) ||
		errors.Is(err, providers.ErrExpiredAuth) ||
		errors.Is(err, providers.ErrRateLimited) ||
		errors.Is(err, context.Canceled) {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		return true
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	msg := err.Error()
	for _, needle := range []string{
		"EOF",
		"timeout",
		"connection reset",
		"connection refused",
		"broken pipe",
		"HTTP 500",
		"HTTP 502",
		"HTTP 503",
		"HTTP 504",
	} {
		if strings.Contains(msg, needle) {
			return true
		}
	}
	return false
}

// classify maps a collector error onto a user-visible status.
func classify(err error) string {
	switch {
	case errors.Is(err, providers.ErrNotConfigured):
		return model.StatusUnconfigured
	case errors.Is(err, providers.ErrExpiredAuth):
		return model.StatusExpiredAuth
	default:
		return model.StatusError
	}
}

func (e *Engine) find(name string) (providers.Provider, bool) {
	for _, p := range e.providers {
		if p.Name() == name {
			return p, true
		}
	}
	return nil, false
}

// ResetCooldown clears the manual-refresh guard and any error backoff, so
// saving credentials is immediately followed by a usable Refresh button.
func (e *Engine) ResetCooldown(names ...string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if len(names) == 0 {
		e.lastRun = make(map[string]time.Time)
		e.failures = make(map[string]int)
		return
	}
	for _, n := range names {
		delete(e.lastRun, n)
		delete(e.failures, n)
	}
}

// RefreshAll triggers every provider, skipping ones still cooling down or
// already running. It returns the per-provider outcome.
func (e *Engine) RefreshAll(ctx context.Context) []model.RunState {
	type result struct {
		idx int
		run model.RunState
	}
	ch := make(chan result, len(e.providers))
	var wg sync.WaitGroup
	for i, p := range e.providers {
		wg.Add(1)
		go func(i int, name string) {
			defer wg.Done()
			run, _ := e.RunOnce(ctx, name, true)
			ch <- result{idx: i, run: run}
		}(i, p.Name())
	}
	wg.Wait()
	close(ch)

	out := make([]model.RunState, 0, len(e.providers))
	for r := range ch {
		out = append(out, r.run)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Provider < out[j].Provider })
	return out
}

// Accounts returns the cached identities for the avatar handler.
func (e *Engine) Accounts() []model.Account { return e.deps.Accounts() }

// Overview assembles the dashboard payload from local data only; it never
// touches an upstream API, which keeps page loads in the millisecond range.
func (e *Engine) Overview(ctx context.Context) (Overview, error) {
	quotas, err := e.store.Snapshots(ctx)
	if err != nil {
		return Overview{}, err
	}
	runs, err := e.store.Runs(ctx)
	if err != nil {
		return Overview{}, err
	}
	events, err := e.store.Events(ctx, 40)
	if err != nil {
		return Overview{}, err
	}
	keys, err := e.store.Keys(ctx)
	if err != nil {
		return Overview{}, err
	}

	accounts := e.deps.Accounts()

	meta := make([]ProviderMeta, 0, len(e.providers))
	for _, p := range e.providers {
		meta = append(meta, ProviderMeta{
			Name:            p.Name(),
			Title:           p.Title(),
			IntervalSeconds: int(p.Interval().Seconds()),
		})
	}
	sort.Slice(meta, func(i, j int) bool { return meta[i].Name < meta[j].Name })

	cooldown := make(map[string]time.Time, len(e.providers))
	var refreshing []string
	e.mu.Lock()
	for _, p := range e.providers {
		name := p.Name()
		if last, ok := e.lastRun[name]; ok {
			cooldown[name] = last.Add(manualCooldown)
		}
		if e.inFlight[name] {
			refreshing = append(refreshing, name)
		}
	}
	e.mu.Unlock()
	sort.Strings(refreshing)

	settings := make(map[string]bool, len(keys))
	for _, k := range keys {
		settings[k] = true
	}

	var sources map[string]string
	if src, ok, err := e.store.Get(ctx, "antigravity_source"); err == nil && ok && src != "" {
		sources = map[string]string{"antigravity": src}
	}

	return Overview{
		GeneratedAt: time.Now(),
		StartedAt:   e.started,
		Providers:   meta,
		Quotas:      quotas,
		Runs:        runs,
		Events:      events,
		Accounts:    accounts,
		Settings:    settings,
		Sources:     sources,
		Cooldown:    cooldown,
		Refreshing:  refreshing,
		Layout:      e.Layout(ctx, quotas, accounts),
	}, nil
}

// notifyWebhook posts an alert to the configured webhook (Slack, Discord or any
// endpoint that accepts JSON). Failures are logged, never retried.
func (e *Engine) notifyWebhook(ctx context.Context, provider, message string) {
	url, ok, err := e.store.Get(ctx, "webhook_url")
	if err != nil || !ok || url == "" {
		return
	}
	payload := map[string]string{
		"text":     "Gauge · " + provider + ": " + message,
		"provider": provider,
		"message":  message,
		"source":   "gauge",
	}
	go func() {
		reqCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := postJSON(reqCtx, e.deps.Client, url, payload); err != nil {
			e.log.Printf("webhook: %v", err)
		}
	}()
}
