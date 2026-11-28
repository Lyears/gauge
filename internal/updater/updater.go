// Package updater implements the Seamless Auto-Update manager for Gauge.
//
// It fetches signed `latest.json` + `latest.json.sig` directly from GitHub
// Releases CDN (no API rate limit), verifies RFC 8032 Ed25519 signatures and
// streamed SHA-256 digests, stages and verifies the extracted `.app` bundle
// before entering `ready_to_restart`, persists an atomic `update-handoff.json`
// on commit, and hands off post-exit atomic `.app` replacement to a detached
// helper process.
package updater

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	AppSlug              = "gauge"
	DefaultRepo          = "abcdlsj/gauge"
	ExpectedBundleID     = "com.abcdlsj.gauge"
	ExpectedBundleName   = "Gauge.app"
	UpdatePubKeyB64      = "KmG/qVA3htcKJDfso2bwfkTXhKSUSEyNRr56eKV+iDA="
	DefaultCheckInterval = 6 * time.Hour
	DefaultInitialDelay  = 20 * time.Second
	HandoffTTL           = 120 * time.Second

	manualCheckCooldown = 30 * time.Second
	maxManifestBytes    = 1 << 20   // 1 MiB
	maxSigBytes         = 4096      // 4 KiB
	maxAssetBytes       = 512 << 20 // 512 MiB
	handoffTTLMS        = int64(HandoffTTL / time.Millisecond)
)

const (
	StateIdle           = "idle"
	StateChecking       = "checking"
	StateAvailable      = "available"
	StateDownloading    = "downloading"
	StateVerifying      = "verifying"
	StateReadyToRestart = "ready_to_restart"
	StateInstalling     = "installing"
	StateError          = "error"
)

// Status is the JSON snapshot returned by GET /api/update.
type Status struct {
	Current    string `json:"current"`
	Latest     string `json:"latest,omitempty"`
	Available  bool   `json:"available"`
	State      string `json:"state"`
	Progress   int    `json:"progress"`
	CanApply   bool   `json:"can_apply"`
	ReleaseURL string `json:"release_url,omitempty"`
	Notes      string `json:"notes,omitempty"`
	Error      string `json:"error,omitempty"`
}

// HandoffPayload is persisted atomically as update-handoff.json right before
// restarting into a newly staged bundle, and consumed once on next startup.
type HandoffPayload struct {
	SchemaVersion int            `json:"schema_version"`
	FromVersion   string         `json:"from_version"`
	ToVersion     string         `json:"to_version"`
	CreatedAtMS   int64          `json:"created_at_ms"`
	TTLMS         int64          `json:"ttl_ms"`
	AppState      map[string]any `json:"app_state"`
}

// Config configures a Manager.
type Config struct {
	Repo           string
	CurrentVersion string
	ManifestURL    string
	PublicKeyB64   string
	CheckInterval  time.Duration
	InitialDelay   time.Duration
	ClientFactory  func(timeout time.Duration) *http.Client
	DataDir        string
	CacheDir       string
	Logger         *log.Logger
	OnQuit         func()
	EnableApply    bool

	// test hooks; left nil in production.
	detectAppFn func() (string, bool)
	stageFn     func(ctx context.Context, archivePath, stageDir, format, bundleName, expectedBundleID string) (string, error)
	launchFn    func(oldPID int, targetApp, stagedApp, stageDir, expectedBundleID string) error
	quitDelay   time.Duration
}

type releaseManifest struct {
	SchemaVersion int                      `json:"schema_version"`
	App           string                   `json:"app"`
	Version       string                   `json:"version"`
	PubDate       string                   `json:"pub_date,omitempty"`
	Channel       string                   `json:"channel,omitempty"`
	ReleaseURL    string                   `json:"release_url,omitempty"`
	Notes         string                   `json:"notes,omitempty"`
	Platforms     map[string]platformAsset `json:"platforms"`
}

type platformAsset struct {
	URL        string `json:"url"`
	Signature  string `json:"signature"`
	SHA256     string `json:"sha256"`
	Size       int64  `json:"size"`
	Format     string `json:"format,omitempty"`
	BundleName string `json:"bundle_name,omitempty"`
	BundleID   string `json:"bundle_id,omitempty"`
	MinOS      string `json:"min_os,omitempty"`
}

type selectedRelease struct {
	version     string
	platformKey string
	asset       platformAsset
	releaseURL  string
	notes       string
}

type stagedUpdate struct {
	version   string
	stageDir  string
	stagedApp string
}

// Manager coordinates periodic update checks, Ed25519-verified background
// staging, atomic handoff persistence, and detached self-update restarts.
type Manager struct {
	repo           string
	currentRaw     string
	currentVer     semver
	currentValid   bool
	manifestURL    string
	allowLocalhost bool
	pubKey         ed25519.PublicKey
	checkInterval  time.Duration
	initialDelay   time.Duration
	clientFactory  func(timeout time.Duration) *http.Client
	cacheDir       string
	handoffPath    string
	log            *log.Logger
	onQuit         func()
	quitDelay      time.Duration
	enableApply    bool
	targetApp      string
	selfUpdatable  bool
	stageFn        func(ctx context.Context, archivePath, stageDir, format, bundleName, expectedBundleID string) (string, error)
	launchFn       func(oldPID int, targetApp, stagedApp, stageDir, expectedBundleID string) error

	mu             sync.Mutex
	started        bool
	status         Status
	etag           string
	lastCheck      time.Time
	selected       *selectedRelease
	staged         *stagedUpdate
	startupHandoff *HandoffPayload
}

// New creates a Manager with sensible defaults, consumes any pending startup
// handoff file once, and cleans up stale staging directories.
func New(cfg Config) *Manager {
	repo := strings.TrimSpace(cfg.Repo)
	if repo == "" {
		repo = DefaultRepo
	}

	manifestURL := strings.TrimSpace(cfg.ManifestURL)
	allowLocalhost := manifestURL != ""
	if envURL := strings.TrimSpace(os.Getenv("GAUGE_UPDATE_MANIFEST_URL")); envURL != "" {
		manifestURL = envURL
		allowLocalhost = true
	}
	if manifestURL == "" {
		manifestURL = fmt.Sprintf("https://github.com/%s/releases/latest/download/latest.json", repo)
	}

	pubKeyB64 := strings.TrimSpace(cfg.PublicKeyB64)
	if envKey := strings.TrimSpace(os.Getenv("GAUGE_UPDATE_TEST_PUBKEY")); envKey != "" {
		pubKeyB64 = envKey
	}
	if pubKeyB64 == "" {
		pubKeyB64 = UpdatePubKeyB64
	}
	pubKey, err := decodePublicKey(pubKeyB64)
	if err != nil {
		// Fall back to the embedded key if an invalid env override is passed.
		pubKey, err = decodePublicKey(UpdatePubKeyB64)
		if err != nil {
			panic(fmt.Sprintf("updater: embedded Ed25519 public key is invalid: %v", err))
		}
	}

	interval := cfg.CheckInterval
	if interval <= 0 {
		interval = DefaultCheckInterval
	}
	delay := cfg.InitialDelay
	if delay < 0 {
		delay = 0
	}
	clientFactory := cfg.ClientFactory
	if clientFactory == nil {
		clientFactory = func(timeout time.Duration) *http.Client {
			return &http.Client{Timeout: timeout}
		}
	}
	logger := cfg.Logger
	if logger == nil {
		logger = log.New(io.Discard, "", 0)
	}
	cacheDir := cfg.CacheDir
	if cacheDir == "" {
		if base, err := os.UserCacheDir(); err == nil {
			cacheDir = filepath.Join(base, "Gauge", "updates")
		} else {
			cacheDir = filepath.Join(os.TempDir(), "gauge-updates")
		}
	}
	dataDir := cfg.DataDir
	if dataDir == "" {
		if base, err := os.UserConfigDir(); err == nil {
			dataDir = filepath.Join(base, "Gauge")
		} else {
			dataDir = cacheDir
		}
	}
	handoffPath := filepath.Join(dataDir, "update-handoff.json")

	rawVer := strings.TrimSpace(cfg.CurrentVersion)
	if override := strings.TrimSpace(os.Getenv("GAUGE_UPDATE_CURRENT_VERSION")); override != "" {
		rawVer = override
	}
	ver, valid := parseSemver(rawVer)
	displayVer := rawVer
	if valid {
		displayVer = ver.String()
	}

	detect := cfg.detectAppFn
	if detect == nil {
		detect = detectSelfAppBundle
	}
	stageFn := cfg.stageFn
	if stageFn == nil {
		stageFn = extractAndVerifyBundle
	}
	launchFn := cfg.launchFn
	if launchFn == nil {
		launchFn = spawnDetachedApplyHelper
	}
	quitDelay := cfg.quitDelay
	if quitDelay == 0 && cfg.launchFn == nil {
		// Let HTTP commit response flush cleanly before tearing down the process.
		quitDelay = 80 * time.Millisecond
	}

	var targetApp string
	var selfUpdatable bool
	if cfg.EnableApply {
		targetApp, selfUpdatable = detect()
	}

	// Consume any pending handoff file once on startup so a broken restore can
	// never cause a crash loop.
	startupHandoff := consumeHandoffFile(handoffPath)
	cleanupStaleStaging(cacheDir)

	return &Manager{
		repo:           repo,
		currentRaw:     rawVer,
		currentVer:     ver,
		currentValid:   valid,
		manifestURL:    manifestURL,
		allowLocalhost: allowLocalhost,
		pubKey:         pubKey,
		checkInterval:  interval,
		initialDelay:   delay,
		clientFactory:  clientFactory,
		cacheDir:       cacheDir,
		handoffPath:    handoffPath,
		log:            logger,
		onQuit:         cfg.OnQuit,
		quitDelay:      quitDelay,
		enableApply:    cfg.EnableApply,
		targetApp:      targetApp,
		selfUpdatable:  selfUpdatable,
		stageFn:        stageFn,
		launchFn:       launchFn,
		startupHandoff: startupHandoff,
		status: Status{
			Current: displayVer,
			State:   StateIdle,
		},
	}
}

// PeekStartupHandoff returns a copy of the startup handoff payload without
// consuming it. Intended for native shell startup (e.g. reopening the popover).
func (m *Manager) PeekStartupHandoff() *HandoffPayload {
	m.mu.Lock()
	defer m.mu.Unlock()
	return cloneHandoff(m.startupHandoff)
}

// TakeStartupHandoff returns and clears the startup handoff payload so the
// frontend consumes it strictly once.
func (m *Manager) TakeStartupHandoff() *HandoffPayload {
	m.mu.Lock()
	defer m.mu.Unlock()
	h := m.startupHandoff
	m.startupHandoff = nil
	return cloneHandoff(h)
}

func cloneHandoff(h *HandoffPayload) *HandoffPayload {
	if h == nil {
		return nil
	}
	cp := *h
	if h.AppState != nil {
		raw, err := json.Marshal(h.AppState)
		if err == nil {
			var stateCopy map[string]any
			if json.Unmarshal(raw, &stateCopy) == nil {
				cp.AppState = stateCopy
			}
		}
	}
	return &cp
}

// Start launches the periodic background update checker. Calling Start more
// than once is a no-op. Dev builds without a valid semver version skip
// automatic checks unless GAUGE_UPDATE_CURRENT_VERSION is set.
func (m *Manager) Start(ctx context.Context) {
	if !m.currentValid {
		return
	}
	m.mu.Lock()
	if m.started {
		m.mu.Unlock()
		return
	}
	m.started = true
	m.mu.Unlock()

	go func() {
		if m.initialDelay > 0 {
			timer := time.NewTimer(m.initialDelay)
			select {
			case <-ctx.Done():
				timer.Stop()
				return
			case <-timer.C:
			}
		}
		m.Check(ctx)

		ticker := time.NewTicker(m.checkInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				m.Check(ctx)
			}
		}
	}()
}

// Status returns a copy of the current update state.
func (m *Manager) Status() Status {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

// Check queries the signed release manifest for the latest release and updates
// the state. Network failures are logged quietly without surfacing an error
// banner on the home page.
func (m *Manager) Check(ctx context.Context) Status {
	return m.check(ctx, false)
}

// CheckManual runs a check unless a recent check already succeeded within the
// cooldown window.
func (m *Manager) CheckManual(ctx context.Context) Status {
	m.mu.Lock()
	recent := !m.lastCheck.IsZero() && time.Since(m.lastCheck) < manualCheckCooldown
	st := m.status
	m.mu.Unlock()
	if recent {
		return st
	}
	return m.check(ctx, true)
}

func (m *Manager) check(ctx context.Context, manual bool) Status {
	if !m.currentValid {
		return m.Status()
	}

	m.mu.Lock()
	switch m.status.State {
	case StateChecking, StateDownloading, StateVerifying, StateReadyToRestart, StateInstalling:
		st := m.status
		m.mu.Unlock()
		return st
	}
	prevState := m.status.State
	etag := m.etag
	if manual {
		etag = ""
		m.status.Error = ""
	}
	m.status.State = StateChecking
	m.mu.Unlock()

	manifest, newETag, notModified, err := m.fetchVerifiedManifest(ctx, etag)

	m.mu.Lock()
	defer m.mu.Unlock()

	// If Apply() somehow raced or state changed unexpectedly, leave it alone.
	if m.status.State != StateChecking {
		return m.status
	}

	if err != nil {
		m.log.Printf("updater: check failed: %v", err)
		m.status.State = prevState
		if manual {
			m.status.Error = err.Error()
		}
		return m.status
	}

	m.lastCheck = time.Now()
	if notModified {
		m.status.State = prevState
		return m.status
	}
	if newETag != "" {
		m.etag = newETag
	}

	latestVer, ok := parseSemver(manifest.Version)
	if !ok {
		m.log.Printf("updater: ignoring unparseable manifest version %q", manifest.Version)
		m.status.State = prevState
		return m.status
	}

	releaseURL := strings.TrimSpace(manifest.ReleaseURL)
	if releaseURL == "" {
		releaseURL = fmt.Sprintf("https://github.com/%s/releases/tag/v%s", m.repo, latestVer.String())
	}

	if compareSemver(latestVer, m.currentVer) <= 0 {
		m.selected = nil
		m.status.Latest = latestVer.String()
		m.status.Available = false
		m.status.CanApply = false
		m.status.ReleaseURL = releaseURL
		m.status.Notes = ""
		m.status.Error = ""
		m.status.State = StateIdle
		return m.status
	}

	platformKey, asset, found := resolvePlatformAsset(manifest.Platforms)

	m.status.Latest = latestVer.String()
	m.status.Available = true
	m.status.ReleaseURL = releaseURL
	m.status.Notes = manifest.Notes
	m.status.Error = ""
	m.status.Progress = 0
	m.status.State = StateAvailable

	if found {
		m.selected = &selectedRelease{
			version:     latestVer.String(),
			platformKey: platformKey,
			asset:       asset,
			releaseURL:  releaseURL,
			notes:       manifest.Notes,
		}
		m.status.CanApply = m.selfUpdatable
	} else {
		m.selected = nil
		m.status.CanApply = false
	}

	m.log.Printf("updater: new version %s available (current %s, can_apply=%v)", latestVer.String(), m.status.Current, m.status.CanApply)
	return m.status
}

// Apply starts downloading, verifying (size, SHA-256, Ed25519), and staging the
// extracted `.app` bundle in the background. When staging succeeds, the manager
// transitions to StateReadyToRestart and waits for CommitRestart.
func (m *Manager) Apply() error {
	m.mu.Lock()
	switch m.status.State {
	case StateDownloading, StateVerifying, StateReadyToRestart, StateInstalling:
		m.mu.Unlock()
		return nil
	}
	if !m.status.Available {
		m.mu.Unlock()
		return errors.New("no update available")
	}
	if !m.status.CanApply || m.selected == nil {
		m.mu.Unlock()
		return errors.New("automatic install is unavailable for this installation")
	}
	sel := *m.selected

	m.status.State = StateDownloading
	m.status.Progress = 0
	m.status.Error = ""
	m.mu.Unlock()

	go m.runDownloadAndStage(sel)
	return nil
}

func (m *Manager) runDownloadAndStage(sel selectedRelease) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
	defer cancel()

	fail := func(err error) {
		m.log.Printf("updater: stage %s failed: %v", sel.version, err)
		m.mu.Lock()
		m.status.State = StateError
		m.status.Progress = 0
		m.status.Error = err.Error()
		m.mu.Unlock()
	}

	if err := validateDownloadURL(sel.asset.URL, m.repo, m.allowLocalhost); err != nil {
		fail(err)
		return
	}
	if sel.asset.Size <= 0 || sel.asset.Size > maxAssetBytes {
		fail(errors.New("release asset size out of allowed bounds"))
		return
	}

	stageDir := filepath.Join(m.cacheDir, sel.version)
	_ = os.RemoveAll(stageDir)
	if err := os.MkdirAll(stageDir, 0o700); err != nil {
		fail(fmt.Errorf("create staging dir: %w", err))
		return
	}

	archivePath := filepath.Join(stageDir, "update.archive")
	gotSHA256, gotSize, err := m.downloadFile(ctx, sel.asset.URL, archivePath, sel.asset.Size)
	if err != nil {
		_ = os.RemoveAll(stageDir)
		fail(fmt.Errorf("download archive: %w", err))
		return
	}

	m.mu.Lock()
	m.status.State = StateVerifying
	m.status.Progress = 100
	m.mu.Unlock()

	if gotSize != sel.asset.Size {
		_ = os.RemoveAll(stageDir)
		fail(fmt.Errorf("archive size mismatch (got %d, expected %d)", gotSize, sel.asset.Size))
		return
	}
	if !strings.EqualFold(gotSHA256, sel.asset.SHA256) {
		_ = os.RemoveAll(stageDir)
		fail(errors.New("archive SHA-256 checksum mismatch"))
		return
	}

	canonical := canonicalAssetPayload(AppSlug, sel.version, sel.platformKey, strings.ToLower(gotSHA256), gotSize)
	if err := verifyEd25519B64(m.pubKey, []byte(canonical), sel.asset.Signature); err != nil {
		_ = os.RemoveAll(stageDir)
		fail(fmt.Errorf("Ed25519 signature verification failed: %w", err))
		return
	}

	bundleName := strings.TrimSpace(sel.asset.BundleName)
	if bundleName == "" {
		bundleName = ExpectedBundleName
	}
	bundleID := strings.TrimSpace(sel.asset.BundleID)
	if bundleID == "" {
		bundleID = ExpectedBundleID
	}
	if bundleID != ExpectedBundleID {
		_ = os.RemoveAll(stageDir)
		fail(fmt.Errorf("manifest bundle ID %q does not match %q", bundleID, ExpectedBundleID))
		return
	}

	stagedApp, err := m.stageFn(ctx, archivePath, stageDir, sel.asset.Format, bundleName, bundleID)
	if err != nil {
		_ = os.RemoveAll(stageDir)
		fail(err)
		return
	}

	m.mu.Lock()
	m.staged = &stagedUpdate{
		version:   sel.version,
		stageDir:  stageDir,
		stagedApp: stagedApp,
	}
	m.status.State = StateReadyToRestart
	m.status.Progress = 100
	m.status.Error = ""
	m.mu.Unlock()

	m.log.Printf("updater: version %s verified and staged; ready to restart", sel.version)
}

// CommitRestart writes update-handoff.json atomically, spawns the detached
// atomic-swap helper, and triggers graceful shutdown via OnQuit.
func (m *Manager) CommitRestart(appState map[string]any) error {
	m.mu.Lock()
	if m.status.State == StateInstalling {
		m.mu.Unlock()
		return nil
	}
	if m.staged == nil {
		m.mu.Unlock()
		return errors.New("no verified staged update ready to install")
	}
	if m.targetApp == "" {
		m.mu.Unlock()
		return errors.New("target app bundle path unavailable")
	}
	staged := *m.staged
	targetApp := m.targetApp
	fromVersion := m.status.Current
	m.status.State = StateInstalling
	m.status.Progress = 100
	m.status.Error = ""
	m.mu.Unlock()

	if appState == nil {
		appState = map[string]any{}
	}
	handoff := HandoffPayload{
		SchemaVersion: 1,
		FromVersion:   fromVersion,
		ToVersion:     staged.version,
		CreatedAtMS:   time.Now().UnixMilli(),
		TTLMS:         handoffTTLMS,
		AppState:      appState,
	}
	if err := writeHandoffFile(m.handoffPath, handoff); err != nil {
		m.mu.Lock()
		m.status.State = StateReadyToRestart
		m.mu.Unlock()
		return err
	}

	if err := m.launchFn(os.Getpid(), targetApp, staged.stagedApp, staged.stageDir, ExpectedBundleID); err != nil {
		_ = os.Remove(m.handoffPath)
		m.mu.Lock()
		m.status.State = StateError
		m.status.Error = err.Error()
		m.mu.Unlock()
		return err
	}

	m.log.Printf("updater: helper launched, quitting for silent restart into %s", targetApp)
	if m.onQuit != nil {
		if m.quitDelay > 0 {
			time.AfterFunc(m.quitDelay, m.onQuit)
		} else {
			go m.onQuit()
		}
	}
	return nil
}

func (m *Manager) httpClient(timeout time.Duration) *http.Client {
	base := m.clientFactory(timeout)
	if base == nil {
		base = &http.Client{Timeout: timeout}
	}
	// Shallow copy so we enforce the download URL allowlist on redirects
	// without mutating a shared client instance.
	c := *base
	prevRedirect := base.CheckRedirect
	c.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if len(via) >= 10 {
			return errors.New("stopped after 10 redirects")
		}
		if err := validateDownloadURL(req.URL.String(), m.repo, m.allowLocalhost); err != nil {
			return err
		}
		if prevRedirect != nil {
			return prevRedirect(req, via)
		}
		return nil
	}
	return &c
}

func (m *Manager) fetchVerifiedManifest(ctx context.Context, etag string) (*releaseManifest, string, bool, error) {
	if err := validateDownloadURL(m.manifestURL, m.repo, m.allowLocalhost); err != nil {
		return nil, "", false, err
	}

	client := m.httpClient(15 * time.Second)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, m.manifestURL, nil)
	if err != nil {
		return nil, "", false, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "Gauge/"+m.currentRaw)
	if etag != "" {
		req.Header.Set("If-None-Match", etag)
	}

	resp, err := client.Do(req)
	if err != nil {
		return nil, "", false, fmt.Errorf("manifest fetch failed: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotModified {
		return nil, etag, true, nil
	}
	if resp.StatusCode != http.StatusOK {
		return nil, "", false, fmt.Errorf("manifest returned %s", resp.Status)
	}

	newETag := resp.Header.Get("ETag")
	manifestBytes, err := io.ReadAll(io.LimitReader(resp.Body, maxManifestBytes+1))
	if err != nil {
		return nil, "", false, fmt.Errorf("read manifest body: %w", err)
	}
	if len(manifestBytes) > maxManifestBytes {
		return nil, "", false, errors.New("manifest exceeds maximum allowed size")
	}

	// Fetch companion Ed25519 signature (`latest.json.sig`) and verify exact manifest bytes.
	sigURL := m.manifestURL + ".sig"
	sigReq, err := http.NewRequestWithContext(ctx, http.MethodGet, sigURL, nil)
	if err != nil {
		return nil, "", false, err
	}
	sigReq.Header.Set("User-Agent", "Gauge/"+m.currentRaw)

	sigResp, err := client.Do(sigReq)
	if err != nil {
		return nil, "", false, fmt.Errorf("manifest signature fetch failed: %w", err)
	}
	defer sigResp.Body.Close()

	if sigResp.StatusCode != http.StatusOK {
		return nil, "", false, fmt.Errorf("manifest signature returned %s", sigResp.Status)
	}
	sigBytes, err := io.ReadAll(io.LimitReader(sigResp.Body, maxSigBytes))
	if err != nil {
		return nil, "", false, fmt.Errorf("read manifest signature: %w", err)
	}

	if err := verifyEd25519B64(m.pubKey, manifestBytes, strings.TrimSpace(string(sigBytes))); err != nil {
		return nil, "", false, fmt.Errorf("manifest Ed25519 verification failed: %w", err)
	}

	var manifest releaseManifest
	if err := json.Unmarshal(manifestBytes, &manifest); err != nil {
		return nil, "", false, fmt.Errorf("parse manifest JSON: %w", err)
	}
	if manifest.SchemaVersion != 1 {
		return nil, "", false, fmt.Errorf("unsupported manifest schema_version %d", manifest.SchemaVersion)
	}
	if manifest.App != AppSlug {
		return nil, "", false, fmt.Errorf("manifest app mismatch: %q", manifest.App)
	}
	return &manifest, newETag, false, nil
}

func (m *Manager) downloadFile(ctx context.Context, rawURL, destPath string, expectedSize int64) (string, int64, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return "", 0, err
	}
	req.Header.Set("User-Agent", "Gauge/"+m.currentRaw)

	resp, err := m.httpClient(5 * time.Minute).Do(req)
	if err != nil {
		return "", 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", 0, fmt.Errorf("download returned %s", resp.Status)
	}

	total := resp.ContentLength
	if total <= 0 {
		total = expectedSize
	}

	partPath := destPath + ".part"
	f, err := os.OpenFile(partPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return "", 0, err
	}

	hasher := sha256.New()
	var written int64
	buf := make([]byte, 32*1024)
	lastPct := -1

	reader := io.LimitReader(resp.Body, maxAssetBytes+1)
	for {
		n, readErr := reader.Read(buf)
		if n > 0 {
			written += int64(n)
			if written > maxAssetBytes {
				f.Close()
				_ = os.Remove(partPath)
				return "", 0, errors.New("download exceeds maximum allowed size")
			}
			if _, werr := f.Write(buf[:n]); werr != nil {
				f.Close()
				_ = os.Remove(partPath)
				return "", 0, werr
			}
			_, _ = hasher.Write(buf[:n])
			if total > 0 {
				pct := int(written * 100 / total)
				if pct > 99 {
					pct = 99
				}
				if pct != lastPct {
					lastPct = pct
					m.mu.Lock()
					if m.status.State == StateDownloading {
						m.status.Progress = pct
					}
					m.mu.Unlock()
				}
			}
		}
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			f.Close()
			_ = os.Remove(partPath)
			return "", 0, readErr
		}
	}

	if err := f.Sync(); err != nil {
		f.Close()
		_ = os.Remove(partPath)
		return "", 0, err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(partPath)
		return "", 0, err
	}
	if err := os.Rename(partPath, destPath); err != nil {
		_ = os.Remove(partPath)
		return "", 0, err
	}
	return hex.EncodeToString(hasher.Sum(nil)), written, nil
}

func canonicalAssetPayload(app, version, platform, sha256Hex string, size int64) string {
	return fmt.Sprintf("v1:%s:%s:%s:%s:%d", app, version, platform, sha256Hex, size)
}

func decodePublicKey(pubkeyB64 string) (ed25519.PublicKey, error) {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(pubkeyB64))
	if err != nil {
		return nil, fmt.Errorf("decode public key base64: %w", err)
	}
	if len(raw) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("public key must be %d bytes, got %d", ed25519.PublicKeySize, len(raw))
	}
	return ed25519.PublicKey(raw), nil
}

func verifyEd25519B64(pubKey ed25519.PublicKey, message []byte, sigB64 string) error {
	sigBytes, err := base64.StdEncoding.DecodeString(strings.TrimSpace(sigB64))
	if err != nil {
		return fmt.Errorf("decode signature base64: %w", err)
	}
	if len(sigBytes) != ed25519.SignatureSize {
		return fmt.Errorf("signature must be %d bytes, got %d", ed25519.SignatureSize, len(sigBytes))
	}
	if !ed25519.Verify(pubKey, message, sigBytes) {
		return errors.New("signature mismatch")
	}
	return nil
}

func validateDownloadURL(rawURL, repo string, allowLocalhost bool) error {
	if allowLocalhost && (strings.HasPrefix(rawURL, "http://127.0.0.1:") || strings.HasPrefix(rawURL, "http://localhost:")) {
		return nil
	}
	if repo == "" {
		repo = DefaultRepo
	}
	allowedPrefixes := []string{
		fmt.Sprintf("https://github.com/%s/", repo),
		"https://objects.githubusercontent.com/",
		"https://release-assets.githubusercontent.com/",
	}
	for _, prefix := range allowedPrefixes {
		if strings.HasPrefix(rawURL, prefix) {
			return nil
		}
	}
	return fmt.Errorf("refusing untrusted update URL: %s", rawURL)
}

func resolvePlatformAsset(platforms map[string]platformAsset) (string, platformAsset, bool) {
	var candidates []string
	switch runtime.GOOS {
	case "darwin":
		switch runtime.GOARCH {
		case "arm64":
			candidates = []string{"darwin-aarch64", "darwin-universal"}
		case "amd64":
			candidates = []string{"darwin-x86_64", "darwin-universal"}
		default:
			candidates = []string{"darwin-universal"}
		}
	case "windows":
		switch runtime.GOARCH {
		case "arm64":
			candidates = []string{"windows-aarch64", "windows-x86_64"}
		default:
			candidates = []string{"windows-x86_64"}
		}
	}
	for _, key := range candidates {
		if asset, ok := platforms[key]; ok {
			return key, asset, true
		}
	}
	return "", platformAsset{}, false
}

func writeHandoffFile(path string, payload HandoffPayload) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return fmt.Errorf("create handoff dir: %w", err)
	}
	data, err := json.MarshalIndent(payload, "", "  ")
	if err != nil {
		return fmt.Errorf("serialize handoff payload: %w", err)
	}
	tmpPath := path + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return fmt.Errorf("open handoff temp file: %w", err)
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("write handoff temp file: %w", err)
	}
	if err := f.Sync(); err != nil {
		f.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("fsync handoff temp file: %w", err)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("close handoff temp file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("rename handoff file: %w", err)
	}
	return nil
}

// consumeHandoffFile atomically consumes update-handoff.json once on startup.
// It renames and deletes the file before returning so a restore bug can never
// cause a crash loop.
func consumeHandoffFile(path string) *HandoffPayload {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return nil
	}
	consuming := path + ".consuming"
	if err := os.Rename(path, consuming); err != nil {
		_ = os.Remove(path)
		return nil
	}
	raw, err := os.ReadFile(consuming)
	_ = os.Remove(consuming)
	if err != nil {
		return nil
	}
	var parsed HandoffPayload
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return nil
	}
	nowMS := time.Now().UnixMilli()
	ageMS := nowMS - parsed.CreatedAtMS
	if ageMS < 0 {
		ageMS = 0
	}
	if parsed.SchemaVersion != 1 || parsed.TTLMS <= 0 || ageMS > parsed.TTLMS {
		return nil
	}
	if parsed.AppState == nil {
		parsed.AppState = map[string]any{}
	}
	return &parsed
}

func cleanupStaleStaging(cacheDir string) {
	entries, err := os.ReadDir(cacheDir)
	if err != nil {
		return
	}
	cutoff := time.Now().Add(-time.Hour)
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			continue
		}
		if info.ModTime().Before(cutoff) {
			_ = os.RemoveAll(filepath.Join(cacheDir, entry.Name()))
		}
	}
}

type semver struct {
	major int
	minor int
	patch int
}

func (v semver) String() string {
	return fmt.Sprintf("%d.%d.%d", v.major, v.minor, v.patch)
}

// parseSemver extracts MAJOR.MINOR.PATCH from strings like "v0.3.1", "0.3.1",
// or "v0.3.1-3-gabc1234-dirty". Returns false for "dev" or commit hashes.
func parseSemver(raw string) (semver, bool) {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "v")
	if s == "" {
		return semver{}, false
	}
	// Drop any prerelease/build suffix (e.g. -3-gabc1234-dirty or +build).
	if i := strings.IndexAny(s, "-+"); i >= 0 {
		s = s[:i]
	}
	parts := strings.Split(s, ".")
	if len(parts) < 2 || len(parts) > 3 {
		return semver{}, false
	}
	major, err := strconv.Atoi(parts[0])
	if err != nil || major < 0 {
		return semver{}, false
	}
	minor, err := strconv.Atoi(parts[1])
	if err != nil || minor < 0 {
		return semver{}, false
	}
	patch := 0
	if len(parts) == 3 {
		patch, err = strconv.Atoi(parts[2])
		if err != nil || patch < 0 {
			return semver{}, false
		}
	}
	return semver{major: major, minor: minor, patch: patch}, true
}

func compareSemver(a, b semver) int {
	if a.major != b.major {
		if a.major < b.major {
			return -1
		}
		return 1
	}
	if a.minor != b.minor {
		if a.minor < b.minor {
			return -1
		}
		return 1
	}
	if a.patch != b.patch {
		if a.patch < b.patch {
			return -1
		}
		return 1
	}
	return 0
}
