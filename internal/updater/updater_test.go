package updater

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func testKeyPair(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey, string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	return pub, priv, base64.StdEncoding.EncodeToString(pub)
}

func signBytesB64(priv ed25519.PrivateKey, msg []byte) string {
	return base64.StdEncoding.EncodeToString(ed25519.Sign(priv, msg))
}

func makeSignedManifest(t *testing.T, priv ed25519.PrivateKey, m releaseManifest) ([]byte, string) {
	t.Helper()
	raw, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		t.Fatalf("marshal manifest: %v", err)
	}
	raw = append(raw, '\n')
	return raw, signBytesB64(priv, raw)
}

func TestEmbeddedPublicKeyValid(t *testing.T) {
	pub, err := decodePublicKey(UpdatePubKeyB64)
	if err != nil {
		t.Fatalf("embedded public key failed to decode: %v", err)
	}
	if len(pub) != ed25519.PublicKeySize {
		t.Fatalf("expected %d-byte pubkey, got %d", ed25519.PublicKeySize, len(pub))
	}
}

func TestParseAndCompareSemver(t *testing.T) {
	tests := []struct {
		raw  string
		want string
		ok   bool
	}{
		{"v0.3.1", "0.3.1", true},
		{"0.3.1", "0.3.1", true},
		{"v0.3.1-3-gabc1234-dirty", "0.3.1", true},
		{"v1.2", "1.2.0", true},
		{"dev", "", false},
		{"abc1234", "", false},
		{"", "", false},
	}
	for _, tc := range tests {
		v, ok := parseSemver(tc.raw)
		if ok != tc.ok {
			t.Errorf("parseSemver(%q) ok = %v, want %v", tc.raw, ok, tc.ok)
			continue
		}
		if ok && v.String() != tc.want {
			t.Errorf("parseSemver(%q) = %s, want %s", tc.raw, v.String(), tc.want)
		}
	}

	a, _ := parseSemver("v0.3.1")
	b, _ := parseSemver("v0.3.2")
	c, _ := parseSemver("v0.10.0")
	d, _ := parseSemver("v1.0.0")
	if compareSemver(a, b) >= 0 {
		t.Errorf("expected %s < %s", a, b)
	}
	if compareSemver(b, c) >= 0 {
		t.Errorf("expected %s < %s", b, c)
	}
	if compareSemver(c, d) >= 0 {
		t.Errorf("expected %s < %s", c, d)
	}
	if compareSemver(a, a) != 0 {
		t.Errorf("expected %s == %s", a, a)
	}
}

func TestEd25519VerifyValidAndTampered(t *testing.T) {
	pub, priv, _ := testKeyPair(t)
	payload := canonicalAssetPayload(AppSlug, "0.9.5", "darwin-universal", "abc123", 42)
	sig := signBytesB64(priv, []byte(payload))

	if err := verifyEd25519B64(pub, []byte(payload), sig); err != nil {
		t.Fatalf("expected valid signature to verify: %v", err)
	}
	if err := verifyEd25519B64(pub, []byte(payload+"x"), sig); err == nil {
		t.Fatal("expected tampered payload to be rejected")
	}
	if err := verifyEd25519B64(pub, []byte(payload), "not-valid-base64!!!"); err == nil {
		t.Fatal("expected invalid base64 signature to be rejected")
	}
}

func TestValidateDownloadURL(t *testing.T) {
	allowed := []string{
		"https://github.com/abcdlsj/gauge/releases/latest/download/latest.json",
		"https://objects.githubusercontent.com/github-production-release-asset/foo.zip",
		"https://release-assets.githubusercontent.com/github-production-release-asset/foo.zip",
	}
	for _, u := range allowed {
		if err := validateDownloadURL(u, DefaultRepo, false); err != nil {
			t.Errorf("expected allowed URL %q, got error: %v", u, err)
		}
	}

	blocked := []string{
		"https://evil.example.com/latest.json",
		"https://github.com/other/repo/releases/latest/download/latest.json",
		"http://127.0.0.1:8080/latest.json",
		"http://localhost:8080/latest.json",
	}
	for _, u := range blocked {
		if err := validateDownloadURL(u, DefaultRepo, false); err == nil {
			t.Errorf("expected blocked URL %q to fail", u)
		}
	}

	if err := validateDownloadURL("http://127.0.0.1:8080/latest.json", DefaultRepo, true); err != nil {
		t.Errorf("expected localhost allowed when allowLocalhost=true: %v", err)
	}
}

func TestCheckSignedManifestAndETag(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)

	manifestBytes, manifestSig := makeSignedManifest(t, priv, releaseManifest{
		SchemaVersion: 1,
		App:           AppSlug,
		Version:       "0.9.5",
		ReleaseURL:    "https://github.com/abcdlsj/gauge/releases/tag/v0.9.5",
		Notes:         "Seamless updater",
		Platforms: map[string]platformAsset{
			"darwin-universal": {
				URL:        "https://github.com/abcdlsj/gauge/releases/download/v0.9.5/Gauge-0.9.5-macos-universal.zip",
				Signature:  "placeholder",
				SHA256:     strings.Repeat("a", 64),
				Size:       1024,
				Format:     "app-zip",
				BundleName: ExpectedBundleName,
				BundleID:   ExpectedBundleID,
			},
		},
	})

	var manifestHits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest.json":
			manifestHits.Add(1)
			if r.Header.Get("If-None-Match") == `"etag-v095"` {
				w.WriteHeader(http.StatusNotModified)
				return
			}
			w.Header().Set("ETag", `"etag-v095"`)
			_, _ = w.Write(manifestBytes)
		case "/latest.json.sig":
			_, _ = w.Write([]byte(manifestSig + "\n"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	t.Setenv("GAUGE_UPDATE_MANIFEST_URL", srv.URL+"/latest.json")
	t.Setenv("GAUGE_UPDATE_TEST_PUBKEY", pubB64)

	m := New(Config{
		CurrentVersion: "v0.9.4",
		DataDir:        t.TempDir(),
		CacheDir:       t.TempDir(),
		EnableApply:    true,
		detectAppFn:    func() (string, bool) { return "/Applications/Gauge.app", true },
	})

	st := m.Check(context.Background())
	if !st.Available || st.Latest != "0.9.5" || st.State != StateAvailable || !st.CanApply || st.Notes != "Seamless updater" {
		t.Fatalf("unexpected status after first check: %+v", st)
	}

	// Second check should hit 304 Not Modified and preserve available state.
	st2 := m.Check(context.Background())
	if !st2.Available || st2.Latest != "0.9.5" || st2.State != StateAvailable {
		t.Fatalf("unexpected status after 304 check: %+v", st2)
	}
	if manifestHits.Load() != 2 {
		t.Fatalf("expected 2 manifest requests, got %d", manifestHits.Load())
	}
}

func TestCheckRejectsTamperedManifestAndMismatchedApp(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)

	goodBytes, goodSig := makeSignedManifest(t, priv, releaseManifest{
		SchemaVersion: 1,
		App:           AppSlug,
		Version:       "0.9.5",
		Platforms:     map[string]platformAsset{},
	})
	tamperedBytes := append([]byte{}, goodBytes...)
	tamperedBytes = append(tamperedBytes, ' ')

	wrongAppBytes, wrongAppSig := makeSignedManifest(t, priv, releaseManifest{
		SchemaVersion: 1,
		App:           "other-app",
		Version:       "0.9.5",
		Platforms:     map[string]platformAsset{},
	})

	cases := []struct {
		name string
		body []byte
		sig  string
	}{
		{"tampered manifest bytes", tamperedBytes, goodSig},
		{"wrong app slug", wrongAppBytes, wrongAppSig},
		{"bad signature", goodBytes, base64.StdEncoding.EncodeToString(make([]byte, 64))},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/latest.json":
					_, _ = w.Write(tc.body)
				case "/latest.json.sig":
					_, _ = w.Write([]byte(tc.sig))
				default:
					http.NotFound(w, r)
				}
			}))
			defer srv.Close()

			m := New(Config{
				CurrentVersion: "v0.9.4",
				ManifestURL:    srv.URL + "/latest.json",
				PublicKeyB64:   pubB64,
				DataDir:        t.TempDir(),
				CacheDir:       t.TempDir(),
			})

			st := m.CheckManual(context.Background())
			if st.Available || st.State != StateIdle || st.Error == "" {
				t.Fatalf("expected rejected manifest to remain idle with error, got %+v", st)
			}
		})
	}
}

func TestCheckUpToDate(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	manifestBytes, manifestSig := makeSignedManifest(t, priv, releaseManifest{
		SchemaVersion: 1,
		App:           AppSlug,
		Version:       "0.9.4",
		ReleaseURL:    "https://github.com/abcdlsj/gauge/releases/tag/v0.9.4",
		Platforms:     map[string]platformAsset{},
	})

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest.json":
			_, _ = w.Write(manifestBytes)
		case "/latest.json.sig":
			_, _ = w.Write([]byte(manifestSig))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	m := New(Config{
		CurrentVersion: "v0.9.4",
		ManifestURL:    srv.URL + "/latest.json",
		PublicKeyB64:   pubB64,
		DataDir:        t.TempDir(),
		CacheDir:       t.TempDir(),
	})
	st := m.Check(context.Background())
	if st.Available || st.State != StateIdle {
		t.Fatalf("expected idle/not available, got %+v", st)
	}
}

func TestApplyTwoPhaseReadyToRestartAndCommitRestart(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)

	zipBytes := []byte("fake-signed-zip-archive-payload-for-gauge-test")
	sum := sha256.Sum256(zipBytes)
	hexSum := hex.EncodeToString(sum[:])
	assetSig := signBytesB64(priv, []byte(canonicalAssetPayload(AppSlug, "0.9.5", "darwin-universal", hexSum, int64(len(zipBytes)))))

	var srvURL string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		manifestBytes, manifestSig := makeSignedManifest(t, priv, releaseManifest{
			SchemaVersion: 1,
			App:           AppSlug,
			Version:       "0.9.5",
			ReleaseURL:    "https://github.com/abcdlsj/gauge/releases/tag/v0.9.5",
			Platforms: map[string]platformAsset{
				"darwin-universal": {
					URL:        srvURL + "/dl/Gauge-0.9.5-macos-universal.zip",
					Signature:  assetSig,
					SHA256:     hexSum,
					Size:       int64(len(zipBytes)),
					Format:     "app-zip",
					BundleName: ExpectedBundleName,
					BundleID:   ExpectedBundleID,
				},
			},
		})
		switch r.URL.Path {
		case "/latest.json":
			_, _ = w.Write(manifestBytes)
		case "/latest.json.sig":
			_, _ = w.Write([]byte(manifestSig))
		case "/dl/Gauge-0.9.5-macos-universal.zip":
			_, _ = w.Write(zipBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	srvURL = srv.URL
	defer srv.Close()

	dataDir := t.TempDir()
	cacheDir := t.TempDir()
	var launchCalls atomic.Int32
	var launchedTarget, launchedBundleID string
	quitCh := make(chan struct{}, 1)

	m := New(Config{
		CurrentVersion: "v0.9.4",
		ManifestURL:    srv.URL + "/latest.json",
		PublicKeyB64:   pubB64,
		DataDir:        dataDir,
		CacheDir:       cacheDir,
		EnableApply:    true,
		OnQuit:         func() { quitCh <- struct{}{} },
		detectAppFn:    func() (string, bool) { return "/Applications/Gauge.app", true },
		stageFn: func(_ context.Context, archivePath, stageDir, _, bundleName, bundleID string) (string, error) {
			data, err := os.ReadFile(archivePath)
			if err != nil {
				return "", err
			}
			if string(data) != string(zipBytes) {
				return "", fmt.Errorf("downloaded archive mismatch")
			}
			if bundleID != ExpectedBundleID {
				return "", fmt.Errorf("unexpected bundleID %q", bundleID)
			}
			staged := filepath.Join(stageDir, "extracted", bundleName)
			if err := os.MkdirAll(staged, 0o700); err != nil {
				return "", err
			}
			return staged, nil
		},
		launchFn: func(_ int, targetApp, _, _, expectedBundleID string) error {
			launchedTarget = targetApp
			launchedBundleID = expectedBundleID
			launchCalls.Add(1)
			return nil
		},
	})

	st := m.Check(context.Background())
	if !st.Available || !st.CanApply {
		t.Fatalf("expected available & can_apply, got %+v", st)
	}
	if err := m.Apply(); err != nil {
		t.Fatalf("Apply failed: %v", err)
	}

	// Phase 1: wait for ready_to_restart (must NOT invoke launchFn or OnQuit yet).
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		st = m.Status()
		if st.State == StateReadyToRestart || st.State == StateError {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if st.State != StateReadyToRestart || st.Progress != 100 {
		t.Fatalf("expected ready_to_restart at 100%%, got %+v", st)
	}
	if launchCalls.Load() != 0 {
		t.Fatalf("launchFn should not run before CommitRestart")
	}

	// Phase 2: CommitRestart writes handoff, spawns helper, and fires OnQuit.
	err := m.CommitRestart(map[string]any{
		"popover_open":   true,
		"settings_open":  true,
		"settings_route": "general/network",
		"scroll_top":     140,
	})
	if err != nil {
		t.Fatalf("CommitRestart failed: %v", err)
	}
	if launchCalls.Load() != 1 || launchedTarget != "/Applications/Gauge.app" || launchedBundleID != ExpectedBundleID {
		t.Fatalf("unexpected launch call: count=%d target=%q id=%q", launchCalls.Load(), launchedTarget, launchedBundleID)
	}
	if st := m.Status(); st.State != StateInstalling {
		t.Fatalf("expected installing state, got %+v", st)
	}
	select {
	case <-quitCh:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for OnQuit")
	}

	// Simulate next launch consuming the persisted handoff file once.
	mNext := New(Config{
		CurrentVersion: "v0.9.5",
		DataDir:        dataDir,
		CacheDir:       cacheDir,
	})
	peeked := mNext.PeekStartupHandoff()
	if peeked == nil || peeked.FromVersion != "0.9.4" || peeked.ToVersion != "0.9.5" {
		t.Fatalf("unexpected peeked handoff: %+v", peeked)
	}
	if open, _ := peeked.AppState["popover_open"].(bool); !open {
		t.Fatalf("expected popover_open=true in handoff: %+v", peeked.AppState)
	}
	// Disk file must already be deleted on startup consumption.
	if _, err := os.Stat(filepath.Join(dataDir, "update-handoff.json")); !os.IsNotExist(err) {
		t.Fatalf("expected update-handoff.json to be deleted after startup consume")
	}
	taken := mNext.TakeStartupHandoff()
	if taken == nil || taken.AppState["settings_route"] != "general/network" {
		t.Fatalf("unexpected taken handoff: %+v", taken)
	}
	if again := mNext.TakeStartupHandoff(); again != nil {
		t.Fatalf("expected second TakeStartupHandoff to return nil, got %+v", again)
	}
}

func TestApplyRejectsTamperedChecksumSizeAndSignature(t *testing.T) {
	_, priv, pubB64 := testKeyPair(t)
	zipBytes := []byte("genuine-archive-content")
	sum := sha256.Sum256(zipBytes)
	hexSum := hex.EncodeToString(sum[:])
	goodSig := signBytesB64(priv, []byte(canonicalAssetPayload(AppSlug, "0.9.5", "darwin-universal", hexSum, int64(len(zipBytes)))))
	badSig := signBytesB64(priv, []byte(canonicalAssetPayload(AppSlug, "0.9.5", "darwin-universal", hexSum, int64(len(zipBytes))+1)))

	cases := []struct {
		name     string
		sha256   string
		size     int64
		sig      string
		download []byte
	}{
		{"sha256 mismatch", strings.Repeat("0", 64), int64(len(zipBytes)), goodSig, zipBytes},
		{"size mismatch", hexSum, int64(len(zipBytes)) + 10, goodSig, zipBytes},
		{"asset signature mismatch", hexSum, int64(len(zipBytes)), badSig, zipBytes},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var srvURL string
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				manifestBytes, manifestSig := makeSignedManifest(t, priv, releaseManifest{
					SchemaVersion: 1,
					App:           AppSlug,
					Version:       "0.9.5",
					Platforms: map[string]platformAsset{
						"darwin-universal": {
							URL:        srvURL + "/dl/zip",
							Signature:  tc.sig,
							SHA256:     tc.sha256,
							Size:       tc.size,
							Format:     "app-zip",
							BundleName: ExpectedBundleName,
							BundleID:   ExpectedBundleID,
						},
					},
				})
				switch r.URL.Path {
				case "/latest.json":
					_, _ = w.Write(manifestBytes)
				case "/latest.json.sig":
					_, _ = w.Write([]byte(manifestSig))
				case "/dl/zip":
					_, _ = w.Write(tc.download)
				default:
					http.NotFound(w, r)
				}
			}))
			srvURL = srv.URL
			defer srv.Close()

			cacheDir := t.TempDir()
			m := New(Config{
				CurrentVersion: "v0.9.4",
				ManifestURL:    srv.URL + "/latest.json",
				PublicKeyB64:   pubB64,
				DataDir:        t.TempDir(),
				CacheDir:       cacheDir,
				EnableApply:    true,
				detectAppFn:    func() (string, bool) { return "/Applications/Gauge.app", true },
			})

			m.Check(context.Background())
			if err := m.Apply(); err != nil {
				t.Fatalf("Apply failed: %v", err)
			}

			deadline := time.Now().Add(3 * time.Second)
			for time.Now().Before(deadline) {
				st := m.Status()
				if st.State == StateError {
					if st.Error == "" {
						t.Fatal("expected non-empty error message")
					}
					if _, err := os.Stat(filepath.Join(cacheDir, "0.9.5")); !os.IsNotExist(err) {
						t.Fatal("expected staging dir to be cleaned up on failure")
					}
					return
				}
				time.Sleep(15 * time.Millisecond)
			}
			t.Fatalf("timed out waiting for error state; status=%+v", m.Status())
		})
	}
}

func TestHandoffOneShotAndTTL(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "update-handoff.json")

	fresh := HandoffPayload{
		SchemaVersion: 1,
		FromVersion:   "0.9.4",
		ToVersion:     "0.9.5",
		CreatedAtMS:   time.Now().UnixMilli(),
		TTLMS:         handoffTTLMS,
		AppState:      map[string]any{"popover_open": true},
	}
	if err := writeHandoffFile(path, fresh); err != nil {
		t.Fatalf("writeHandoffFile: %v", err)
	}
	got := consumeHandoffFile(path)
	if got == nil || got.ToVersion != "0.9.5" {
		t.Fatalf("expected valid handoff, got %+v", got)
	}
	if again := consumeHandoffFile(path); again != nil {
		t.Fatalf("expected one-shot handoff consumption, got %+v", again)
	}

	// Expired handoff is discarded and deleted.
	expired := fresh
	expired.CreatedAtMS = time.Now().Add(-3 * time.Minute).UnixMilli()
	expired.TTLMS = 60_000
	if err := writeHandoffFile(path, expired); err != nil {
		t.Fatalf("write expired handoff: %v", err)
	}
	if got := consumeHandoffFile(path); got != nil {
		t.Fatalf("expected expired handoff to be discarded, got %+v", got)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("expected expired handoff file to be removed")
	}
}
