package browsercookie

import (
	"database/sql"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

func TestHostKeysFor(t *testing.T) {
	got := hostKeysFor("colab.clients6.google.com")
	want := []string{"colab.clients6.google.com", ".colab.clients6.google.com", ".clients6.google.com", ".google.com"}
	if !slices.Equal(got, want) {
		t.Fatalf("hostKeysFor(colab.clients6.google.com) = %v, want %v", got, want)
	}

	got = hostKeysFor(".google.com")
	want = []string{"google.com", ".google.com"}
	if !slices.Equal(got, want) {
		t.Fatalf("hostKeysFor(.google.com) = %v, want %v", got, want)
	}
}

func TestHeaderIgnoresSiblingSubdomains(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "Cookies")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
		CREATE TABLE cookies (
			host_key TEXT NOT NULL,
			name TEXT NOT NULL,
			value TEXT NOT NULL,
			encrypted_value BLOB NOT NULL,
			expires_utc INTEGER NOT NULL,
			last_update_utc INTEGER NOT NULL
		);
		INSERT INTO cookies VALUES ('.google.com', 'SID', 'root-sid', X'', 0, 100);
		INSERT INTO cookies VALUES ('.google.com', 'SAPISID', 'root-sapisid', X'', 0, 100);
		INSERT INTO cookies VALUES ('chromewebstore.google.com', 'OSID', 'wrong-osid', X'', 0, 200);
		INSERT INTO cookies VALUES ('accounts.google.com', 'LSID', 'wrong-lsid', X'', 0, 200);
		INSERT INTO cookies VALUES ('.clients6.google.com', 'OSID', 'clients6-osid', X'', 0, 150);
	`)
	if err != nil {
		t.Fatal(err)
	}
	_ = db.Close()

	c := &Chrome{profile: dir}
	header, err := c.Header("colab.clients6.google.com", []string{"SID", "SAPISID", "OSID", "LSID"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(header, "SID=root-sid") || !strings.Contains(header, "SAPISID=root-sapisid") {
		t.Fatalf("missing .google.com cookies: %q", header)
	}
	if !strings.Contains(header, "OSID=clients6-osid") {
		t.Fatalf("missing matching parent cookie: %q", header)
	}
	if strings.Contains(header, "wrong-osid") || strings.Contains(header, "wrong-lsid") {
		t.Fatalf("leaked sibling subdomain cookies: %q", header)
	}
}
