package app

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/abcdlsj/gauge/internal/updater"
)

func TestUpdateEndpoints(t *testing.T) {
	a := newTestApp(t)

	code, body := do(t, a, http.MethodGet, "/api/update", "")
	if code != http.StatusOK {
		t.Fatalf("GET /api/update: %d", code)
	}
	if body["state"] != "idle" {
		t.Fatalf("expected idle state, got %v", body)
	}
	if body["available"] != false {
		t.Fatalf("expected available=false, got %v", body)
	}

	// Apply when no update is available should return 409 Conflict.
	code, _ = do(t, a, http.MethodPost, "/api/update/apply", "")
	if code != http.StatusConflict {
		t.Fatalf("POST /api/update/apply without update: got %d, want 409", code)
	}

	// Commit when no update is staged should return 409 Conflict.
	code, _ = do(t, a, http.MethodPost, "/api/update/commit", `{"app_state":{"popover_open":true}}`)
	if code != http.StatusConflict {
		t.Fatalf("POST /api/update/commit without staged update: got %d, want 409", code)
	}

	// Invalid JSON to commit should return 400 Bad Request.
	code, _ = do(t, a, http.MethodPost, "/api/update/commit", `{not-json`)
	if code != http.StatusBadRequest {
		t.Fatalf("POST /api/update/commit invalid json: got %d, want 400", code)
	}

	// Handoff when none exists returns 200 with handoff: null.
	code, body = do(t, a, http.MethodGet, "/api/update/handoff", "")
	if code != http.StatusOK {
		t.Fatalf("GET /api/update/handoff: %d", code)
	}
	if body["handoff"] != nil {
		t.Fatalf("expected nil handoff, got %v", body)
	}
}

func TestUpdateHandoffEndpointOneShot(t *testing.T) {
	dir := t.TempDir()
	handoff := updater.HandoffPayload{
		SchemaVersion: 1,
		FromVersion:   "0.9.4",
		ToVersion:     "0.9.5",
		CreatedAtMS:   time.Now().UnixMilli(),
		TTLMS:         int64(updater.HandoffTTL / time.Millisecond),
		AppState: map[string]any{
			"popover_open":   true,
			"settings_open":  true,
			"settings_route": "general",
			"scroll_top":     80,
		},
	}
	raw, err := json.Marshal(handoff)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "update-handoff.json"), raw, 0o600); err != nil {
		t.Fatal(err)
	}

	a, err := New(context.Background(), Config{
		DataDir: dir,
		DBPath:  filepath.Join(dir, "quota.db"),
		KeyPath: filepath.Join(dir, "gauge.key"),
		Logger:  log.New(io.Discard, "", 0),
		Version: "v0.9.5",
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { a.Close() })

	// Native shell peeks before frontend consumes.
	peeked := a.Updater.PeekStartupHandoff()
	if peeked == nil || peeked.ToVersion != "0.9.5" {
		t.Fatalf("expected PeekStartupHandoff to see handoff, got %+v", peeked)
	}

	// First GET /api/update/handoff consumes and returns the payload.
	code, body := do(t, a, http.MethodGet, "/api/update/handoff", "")
	if code != http.StatusOK {
		t.Fatalf("GET /api/update/handoff: %d", code)
	}
	hMap, ok := body["handoff"].(map[string]any)
	if !ok || hMap["to_version"] != "0.9.5" {
		t.Fatalf("expected handoff payload, got %v", body)
	}
	stMap, _ := hMap["app_state"].(map[string]any)
	if stMap["settings_route"] != "general" {
		t.Fatalf("expected settings_route=general, got %v", stMap)
	}

	// Second GET /api/update/handoff must return null (one-shot).
	code, body = do(t, a, http.MethodGet, "/api/update/handoff", "")
	if code != http.StatusOK {
		t.Fatalf("second GET /api/update/handoff: %d", code)
	}
	if body["handoff"] != nil {
		t.Fatalf("expected second handoff read to be nil, got %v", body)
	}
}
