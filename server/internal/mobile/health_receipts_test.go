package mobile

import (
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const syncHeader = "13:550E8400-E29B-41D4-A716-446655440000:hk_observer:background"

func TestHealthReceipts(t *testing.T) {
	a := setup(t)
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	put := func(body, auth string, status int, headers ...string) {
		t.Helper()
		r := httptest.NewRequest("PUT", healthURL, strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+auth)
		for _, h := range headers {
			r.Header.Add("X-Health-Sync", h)
		}
		w := httptest.NewRecorder()
		a.Handler().ServeHTTP(w, r)
		if w.Code != status {
			t.Fatalf("got %d want %d", w.Code, status)
		}
	}
	raw := fixture(t, "health-day-2026-06-15")
	put(raw, "invalid", 401, syncHeader)
	put(raw, token, 200, strings.Replace(syncHeader, "hk_observer", "private", 1))
	put(raw, token, 409)
	put(raw, token, 409, syncHeader, syncHeader)
	for _, bad := range []string{"-1", "4294967296", "0", "not-a-number"} {
		put(raw, token, 409, strings.Replace(syncHeader, "13:", bad+":", 1))
	}
	put(raw, token, 409, strings.Replace(syncHeader, "background", "private", 1))
	put(raw, token, 409, strings.Replace(syncHeader, "550E8400", "private", 1))
	if _, err := os.Stat(a.healthReceipts.root); !os.IsNotExist(err) {
		t.Fatal("unexpected journal")
	}
	put("private", token, 422, syncHeader)
	put(raw, token, 409, syncHeader)
	put(strings.Replace(raw, "07:10:04", "07:10:05", 1), token, 200, syncHeader)
	dir := filepath.Join(a.healthReceipts.root, "one")
	files, err := os.ReadDir(dir)
	if err != nil || len(files) != 3 {
		t.Fatal("missing receipts", err)
	}
	for i, f := range files {
		data, err := os.ReadFile(filepath.Join(dir, f.Name()))
		var rec healthReceipt
		info, _ := f.Info()
		if err != nil || info.Mode().Perm() != 0600 || json.Unmarshal(data, &rec) != nil || len(decode(t, string(data))) != 6 ||
			rec.Received.IsZero() || rec.Trigger != "hk_observer" || rec.State != "background" || rec.Build != 13 || rec.SyncID != "550e8400-e29b-41d4-a716-446655440000" ||
			rec.Outcome != []string{"invalid_health_day", "stale_snapshot", "stored"}[i] {
			t.Fatal("incorrect receipt")
		}
	}
	a.healthReceipts.root = filepath.Join(dir, files[0].Name())
	put(strings.Replace(raw, "07:10:04", "07:10:06", 1), token, 200, syncHeader)
}

func TestHealthReceiptRecovery(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "one")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	for i := -1; i <= maxHealthReceipts; i++ {
		stamp := now.Add(time.Duration(i) * time.Nanosecond)
		if i < 0 {
			stamp = now.Add(-73 * time.Hour)
		}
		if err := os.WriteFile(filepath.Join(dir, fmt.Sprintf("%d-00000000000000000000000000000000.json", stamp.UnixNano())), nil, 0600); err != nil {
			t.Fatal(err)
		}
	}
	other := filepath.Join(root, "two")
	if err := os.Mkdir(other, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(other, fmt.Sprintf("%d-00000000000000000000000000000000.json", now.Add(-73*time.Hour).UnixNano())), nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(other, "unrelated"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	j := newHealthJournal(root)
	if files, _ := os.ReadDir(other); len(files) != 1 || files[0].Name() != "unrelated" {
		t.Fatal("restart cleanup")
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	files, _ := os.ReadDir(dir)
	if len(files) != maxHealthReceipts || j.timers[dir] == nil || files[0].Name() != fmt.Sprintf("%d-00000000000000000000000000000000.json", now.UnixNano()+1) {
		t.Fatal("restart cap or scheduling")
	}
	j.prune(dir, now.Add(73*time.Hour))
	if files, _ := os.ReadDir(dir); len(files) != 0 || len(j.timers) != 0 {
		t.Fatal("expired receipts retained")
	}
}
