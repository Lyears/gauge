package providers

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/abcdlsj/gauge/internal/store"
)

func newTestDeps(t *testing.T) *Deps {
	t.Helper()
	key := make([]byte, 32)
	st, err := store.Open("file:"+filepath.Join(t.TempDir(), "test.db")+"?_pragma=journal_mode(WAL)", key)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	if err := st.InitSchema(context.Background()); err != nil {
		t.Fatal(err)
	}
	return &Deps{
		Store:  st,
		Client: &http.Client{},
		Log:    log.New(io.Discard, "", 0),
		tokens: make(map[string]cachedToken),
	}
}

func TestAntigravityPrefersLocalIDEOverRemote(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)

	// Configure a remote refresh token so collectRemote WOULD run if not
	// short-circuited by the local IDE.
	if err := d.Store.Set(ctx, "antigravity_refresh_token", "1//fake-token"); err != nil {
		t.Fatal(err)
	}

	// Local IDE language server mock.
	localSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Codeium-Csrf-Token") != "test-csrf" {
			http.Error(w, "bad csrf", http.StatusForbidden)
			return
		}
		switch r.URL.Path {
		case languageServerRPC:
			_, _ = w.Write([]byte(`{
				"userStatus": {
					"name": "Alice",
					"email": "alice@example.com",
					"userTier": {"id": "g1-pro-tier", "name": "Pro"},
					"planStatus": {
						"planInfo": {"monthlyPromptCredits": 500, "monthlyFlowCredits": 100},
						"availablePromptCredits": 400,
						"availableFlowCredits": 80
					}
				}
			}`))
		case quotaSummaryRPC:
			_, _ = w.Write([]byte(`{
				"response": {
					"groups": [
						{"displayName": "Gemini", "buckets": [
							{"window": "5h", "remainingFraction": 0.8},
							{"window": "weekly", "remainingFraction": 0.9}
						]},
						{"displayName": "Claude", "buckets": [
							{"window": "5h", "remainingFraction": 0.6}
						]}
					]
				}
			}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer localSrv.Close()

	u, err := url.Parse(localSrv.URL)
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(u.Port())
	if err != nil {
		t.Fatal(err)
	}

	// Write a hub discovery file pointing at our mock IDE with the current live PID.
	hubDir := t.TempDir()
	hubJSON, _ := json.Marshal(hubDiscovery{
		PID:       os.Getpid(),
		HTTPPort:  port,
		CSRFToken: "test-csrf",
	})
	if err := os.WriteFile(filepath.Join(hubDir, "hub_1.json"), hubJSON, 0o600); err != nil {
		t.Fatal(err)
	}

	origRoots := hubRoots
	hubRoots = []string{hubDir}
	t.Cleanup(func() { hubRoots = origRoots })

	// Point Cloud Code hosts to a trap server; any remote request must fail the test.
	remoteTrap := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("unexpected remote Cloud Code request: %s %s", r.Method, r.URL.Path)
		http.Error(w, "should not be called", http.StatusInternalServerError)
	}))
	defer remoteTrap.Close()

	origHosts := cloudCodeHosts
	cloudCodeHosts = []string{remoteTrap.URL}
	t.Cleanup(func() { cloudCodeHosts = origHosts })

	snaps, err := (Antigravity{}).Collect(ctx, d)
	if err != nil {
		t.Fatalf("Collect failed: %v", err)
	}
	if len(snaps) < 2 {
		t.Fatalf("expected family snapshots from local IDE, got %d", len(snaps))
	}
	if src := d.Setting(ctx, "antigravity_source"); src != "local_ide" {
		t.Fatalf("antigravity_source = %q, want local_ide", src)
	}
	accounts := d.Accounts()
	if len(accounts) != 1 || accounts[0].Email != "alice@example.com" || accounts[0].TierID != "g1-pro-tier" {
		t.Fatalf("accounts = %+v, want the IDE's account", accounts)
	}
	if got := d.lastIDEAccount(ctx); got.Email != "alice@example.com" {
		t.Fatalf("IDE account not remembered: %+v", got)
	}
}

func TestCallLanguageServerFallsBackToHTTPS(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)

	tlsSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS == nil {
			http.Error(w, "expected TLS", http.StatusBadRequest)
			return
		}
		_, _ = w.Write([]byte(`{"userStatus":{"email":"tls@example.com"}}`))
	}))
	defer tlsSrv.Close()

	u, err := url.Parse(tlsSrv.URL)
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(u.Port())
	if err != nil {
		t.Fatal(err)
	}

	hub := hubDiscovery{
		PID:       os.Getpid(),
		HTTPPort:  0,
		HTTPSPort: port,
		CSRFToken: "csrf",
	}
	status, err := fetchLocalStatus(ctx, d, hub)
	if err != nil {
		t.Fatalf("HTTPS fallback failed: %v", err)
	}
	if status.Email != "tls@example.com" {
		t.Fatalf("email = %q, want tls@example.com", status.Email)
	}
}

func TestDiscoverHubSkipsDeadProcess(t *testing.T) {
	hubDir := t.TempDir()
	hubJSON, _ := json.Marshal(hubDiscovery{
		PID:       99999999,
		HTTPPort:  12345,
		CSRFToken: "stale",
	})
	if err := os.WriteFile(filepath.Join(hubDir, "hub_dead.json"), hubJSON, 0o600); err != nil {
		t.Fatal(err)
	}

	origRoots := hubRoots
	hubRoots = []string{hubDir}
	t.Cleanup(func() { hubRoots = origRoots })

	if _, err := discoverHub(); err == nil {
		t.Fatal("expected error when no hub process is alive")
	}
}

func TestAntigravityRejectsStaleIDEPoolsWithoutOAuth(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)

	past := time.Now().UTC().Add(-2 * time.Hour).Format(time.RFC3339)
	localSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case languageServerRPC:
			_, _ = w.Write([]byte(`{"userStatus":{"name":"Alice","email":"alice@example.com","userTier":{"id":"g1-ultra-lite-tier","name":"Ultra"}}}`))
		case quotaSummaryRPC:
			_, _ = w.Write([]byte(`{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"window":"5h","remainingFraction":0.9,"resetTime":"` + past + `"}]}]}}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer localSrv.Close()

	u, _ := url.Parse(localSrv.URL)
	port, _ := strconv.Atoi(u.Port())
	hubDir := t.TempDir()
	raw, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: port, CSRFToken: "c"})
	if err := os.WriteFile(filepath.Join(hubDir, "hub_stale.json"), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	origRoots := hubRoots
	hubRoots = []string{hubDir}
	t.Cleanup(func() { hubRoots = origRoots })

	_, err := (Antigravity{}).Collect(ctx, d)
	if err == nil || !strings.Contains(err.Error(), "stale quota") {
		t.Fatalf("Collect err = %v, want stale quota error", err)
	}
}

func TestAntigravityPrefersFreshHubAndFallsBackToOAuthWhenStale(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)

	future := time.Now().UTC().Add(3 * time.Hour).Format(time.RFC3339)
	past := time.Now().UTC().Add(-2 * time.Hour).Format(time.RFC3339)
	var staleIDE atomic.Bool

	localSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case languageServerRPC:
			_, _ = w.Write([]byte(`{"userStatus":{"name":"Alice","email":"alice@example.com","userTier":{"id":"g1-ultra-lite-tier"},"planStatus":{"planInfo":{"monthlyPromptCredits":500},"availablePromptCredits":400}}}`))
		case quotaSummaryRPC:
			reset := future
			if staleIDE.Load() {
				reset = past
			}
			_, _ = w.Write([]byte(`{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"window":"5h","remainingFraction":0.9,"resetTime":"` + reset + `"}]}]}}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer localSrv.Close()

	u, _ := url.Parse(localSrv.URL)
	port, _ := strconv.Atoi(u.Port())
	hubDir := t.TempDir()
	raw, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: port, CSRFToken: "c"})
	if err := os.WriteFile(filepath.Join(hubDir, "hub_1.json"), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	origRoots := hubRoots
	hubRoots = []string{hubDir}
	t.Cleanup(func() { hubRoots = origRoots })

	var cloudCalls atomic.Int32
	cloudSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/token":
			_, _ = w.Write([]byte(`{"access_token":"at-1","expires_in":3600}`))
		case r.URL.Path == "/userinfo":
			_, _ = w.Write([]byte(`{"email":"alice@example.com","name":"Alice"}`))
		case strings.HasSuffix(r.URL.Path, ":loadCodeAssist"):
			cloudCalls.Add(1)
			_, _ = w.Write([]byte(`{"paidTier":{"id":"g1-ultra-lite-tier"}}`))
		case strings.HasSuffix(r.URL.Path, ":fetchAvailableModels"):
			_, _ = w.Write([]byte(`{"models":{"gemini-4-neon":{"quotaInfo":{"remainingFraction":0.42}}}}`))
		case strings.HasSuffix(r.URL.Path, ":retrieveUserQuotaSummary"):
			_, _ = w.Write([]byte(`{"groups":[{"displayName":"Gemini Models","buckets":[{"window":"5h","remainingFraction":0.42,"resetTime":"` + future + `"}]}]}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer cloudSrv.Close()
	origHosts, origUser, origToken := cloudCodeHosts, userInfoEndpoint, tokenEndpoint
	cloudCodeHosts = []string{cloudSrv.URL}
	userInfoEndpoint = cloudSrv.URL + "/userinfo"
	tokenEndpoint = cloudSrv.URL + "/token"
	t.Cleanup(func() { cloudCodeHosts, userInfoEndpoint, tokenEndpoint = origHosts, origUser, origToken })

	if err := d.Store.Set(ctx, "antigravity_refresh_token", "rt-alice"); err != nil {
		t.Fatal(err)
	}

	// Fresh local hub wins over OAuth (90%, zero Cloud Code quota calls).
	snaps, err := (Antigravity{}).Collect(ctx, d)
	if err != nil {
		t.Fatalf("Collect failed: %v", err)
	}
	if src := d.Setting(ctx, "antigravity_source"); src != sourceLocalIDE {
		t.Fatalf("antigravity_source = %q, want %q", src, sourceLocalIDE)
	}
	if cloudCalls.Load() != 0 {
		t.Fatalf("cloudCalls = %d, want 0 while local hub is fresh", cloudCalls.Load())
	}
	var gotGemini float64
	for _, sn := range snaps {
		if sn.Metric == "gemini_models" {
			gotGemini = sn.Remaining
		}
	}
	if gotGemini != 90 {
		t.Fatalf("gemini remaining = %v, want 90 from fresh local hub", gotGemini)
	}

	// When the local hub returns stale pools, fall back to OAuth (42%).
	staleIDE.Store(true)
	snaps, err = (Antigravity{}).Collect(ctx, d)
	if err != nil {
		t.Fatalf("Collect fallback failed: %v", err)
	}
	if src := d.Setting(ctx, "antigravity_source"); src != sourceCloudAPI {
		t.Fatalf("antigravity_source = %q, want %q", src, sourceCloudAPI)
	}
	if cloudCalls.Load() != 1 {
		t.Fatalf("cloudCalls = %d, want 1 after stale local hub", cloudCalls.Load())
	}
	for _, sn := range snaps {
		if sn.Metric == "gemini_models" {
			gotGemini = sn.Remaining
		}
	}
	if gotGemini != 42 {
		t.Fatalf("gemini fallback remaining = %v, want 42 from Cloud Code OAuth", gotGemini)
	}
	accounts := d.Accounts()
	if len(accounts) != 1 || !accounts[0].IDEUp {
		t.Fatalf("accounts = %+v, want IDEUp=true", accounts)
	}
}

func TestCollectLocalSkipsStaleHubForFreshHub(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)

	past := time.Now().UTC().Add(-3 * time.Hour).Format(time.RFC3339)
	future := time.Now().UTC().Add(3 * time.Hour).Format(time.RFC3339)

	makeSrv := func(frac string, reset string) int {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case languageServerRPC:
				_, _ = w.Write([]byte(`{"userStatus":{"email":"a@x"}}`))
			case quotaSummaryRPC:
				_, _ = w.Write([]byte(`{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"window":"5h","remainingFraction":` + frac + `,"resetTime":"` + reset + `"}]}]}}`))
			}
		}))
		t.Cleanup(srv.Close)
		u, _ := url.Parse(srv.URL)
		p, _ := strconv.Atoi(u.Port())
		return p
	}

	stalePort := makeSrv("0.9", past)
	freshPort := makeSrv("0.55", future)

	hubDir := t.TempDir()
	oldFile := filepath.Join(hubDir, "hub_fresh.json")
	newFile := filepath.Join(hubDir, "hub_stale.json")
	b1, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: freshPort, CSRFToken: "c"})
	b2, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: stalePort, CSRFToken: "c"})
	_ = os.WriteFile(oldFile, b1, 0o600)
	_ = os.WriteFile(newFile, b2, 0o600)
	older := time.Now().Add(-time.Hour)
	_ = os.Chtimes(oldFile, older, older)

	origRoots := hubRoots
	hubRoots = []string{hubDir}
	t.Cleanup(func() { hubRoots = origRoots })

	reading, ok := collectLocal(ctx, d)
	if !ok || len(reading.pools) != 1 || reading.pools[0].remaining < 54.9 || reading.pools[0].remaining > 55.1 {
		t.Fatalf("collectLocal = %+v, ok=%v; want fresh hub (55%%)", reading, ok)
	}
}

func TestHubClientVersionPicksHighestSemver(t *testing.T) {
	dir := t.TempDir()
	fHigh := filepath.Join(dir, "hub_old_high.json")
	fLow := filepath.Join(dir, "hub_new_low.json")
	_ = os.WriteFile(fHigh, []byte(`{"pid":1,"httpPort":1,"lsVersion":"2.35.0","csrfToken":"x"}`), 0o600)
	_ = os.WriteFile(fLow, []byte(`{"pid":2,"httpPort":2,"lsVersion":"2.31.0","csrfToken":"x"}`), 0o600)
	older := time.Now().Add(-time.Hour)
	_ = os.Chtimes(fHigh, older, older)

	origRoots := hubRoots
	hubRoots = []string{dir}
	t.Cleanup(func() { hubRoots = origRoots })

	if got := hubClientVersion(); got != "2.35.0" {
		t.Fatalf("hubClientVersion = %q, want 2.35.0", got)
	}
}

func TestAntigravityHasFreshCredentialsWhenIDEStarts(t *testing.T) {
	ctx := context.Background()
	d := newTestDeps(t)
	_ = d.Store.Set(ctx, "antigravity_source", sourceIDEOffline)

	dir := t.TempDir()
	origRoots := hubRoots
	hubRoots = []string{dir}
	t.Cleanup(func() { hubRoots = origRoots })

	if (Antigravity{}).HasFreshCredentials(ctx, d) {
		t.Fatal("HasFreshCredentials = true without a live hub")
	}

	raw, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: 12345, CSRFToken: "c"})
	_ = os.WriteFile(filepath.Join(dir, "hub_1.json"), raw, 0o600)
	if !(Antigravity{}).HasFreshCredentials(ctx, d) {
		t.Fatal("HasFreshCredentials = false after live hub appeared")
	}
}

func TestLiveHubsPrioritizesAntigravityOverGeminiApp(t *testing.T) {
	dir := t.TempDir()
	agyFile := filepath.Join(dir, "hub_56623.json")
	gemFile := filepath.Join(dir, "hub_64512.json")

	// Give Gemini.app a newer mtime than Antigravity.app; Antigravity must still win.
	bAgy, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: 56623, CSRFToken: "agy"})
	bGem, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: 64512, CSRFToken: "gem"})
	if err := os.WriteFile(agyFile, bAgy, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(gemFile, bGem, 0o600); err != nil {
		t.Fatal(err)
	}
	older := time.Now().Add(-time.Hour)
	_ = os.Chtimes(agyFile, older, older)

	origRoots := hubRoots
	origCmd := hubProcessCommand
	hubRoots = []string{dir}
	t.Cleanup(func() {
		hubRoots = origRoots
		hubProcessCommand = origCmd
	})

	// When only Gemini.app runs, it is still usable as a fallback hub.
	hubProcessCommand = func(int) string {
		return "/Applications/Gemini.app/Contents/Helpers/agy --hub --hub-port=64512 --use_host_auth --app_data_dir=antigravity"
	}
	hubs, err := liveHubs()
	if err != nil || len(hubs) != 2 {
		t.Fatalf("liveHubs (gemini fallback) = %+v, %v", hubs, err)
	}

	// Differentiate by PID: Antigravity hub (os.Getpid()) vs Gemini.app hub (os.Getppid()).
	bAgy2, _ := json.Marshal(hubDiscovery{PID: os.Getpid(), HTTPPort: 56623, CSRFToken: "agy"})
	bGem2, _ := json.Marshal(hubDiscovery{PID: os.Getppid(), HTTPPort: 64512, CSRFToken: "gem"})
	_ = os.WriteFile(agyFile, bAgy2, 0o600)
	_ = os.WriteFile(gemFile, bGem2, 0o600)
	_ = os.Chtimes(agyFile, older, older)

	hubProcessCommand = func(pid int) string {
		if pid == os.Getppid() {
			return "/Applications/Gemini.app/Contents/Helpers/agy --hub --hub-port=64512 --use_host_auth"
		}
		return "/Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone"
	}
	hubs, err = liveHubs()
	if err != nil || len(hubs) != 2 {
		t.Fatalf("liveHubs (both) = %+v, %v", hubs, err)
	}
	if hubs[0].HTTPPort != 56623 || hubs[1].HTTPPort != 64512 {
		t.Fatalf("order = [%d, %d], want Antigravity (56623) before Gemini.app (64512)", hubs[0].HTTPPort, hubs[1].HTTPPort)
	}
}
