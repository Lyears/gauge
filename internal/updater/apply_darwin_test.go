//go:build darwin

package updater

import (
	"os"
	"path/filepath"
	"testing"
)

func TestInspectAppBundlePath(t *testing.T) {
	if dir, ok := inspectAppBundlePath("/Volumes/Gauge/Gauge.app/Contents/MacOS/Gauge"); ok || dir != "" {
		t.Fatalf("expected DMG path to be rejected, got dir=%q ok=%v", dir, ok)
	}

	tmp := t.TempDir()
	exe := filepath.Join(tmp, "Gauge.app", "Contents", "MacOS", "Gauge")
	if err := os.MkdirAll(filepath.Dir(exe), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(exe, []byte("bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	appDir, ok := inspectAppBundlePath(exe)
	if !ok || filepath.Base(appDir) != "Gauge.app" {
		t.Fatalf("expected writable Gauge.app bundle, got dir=%q ok=%v", appDir, ok)
	}
}
