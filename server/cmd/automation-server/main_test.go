package main

import (
	"context"
	"github.com/andreyvit/automation/server/internal/t3"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/andreyvit/automation/server/internal/bot"
	bolt "go.etcd.io/bbolt"
)

func TestPrivateConfig(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.json")
	data := `{"TelegramToken":"a","ScribeKey":"b","StatusToken":"01234567890123456789012345678901"}`
	if err := os.WriteFile(path, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := load(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := load(path); err == nil {
		t.Fatal("accepted public config")
	}
	if err := os.Chmod(path, 0600); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{data + "{}", strings.Replace(data, "ScribeKey", "typo", 1), "{}"} {
		if err := os.WriteFile(path, []byte(bad), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := load(path); err == nil {
			t.Fatal("accepted malformed config")
		}
	}
}
func TestPrivateStatus(t *testing.T) {
	db, err := bolt.Open(filepath.Join(t.TempDir(), "db"), 0600, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	service, err := bot.New(bot.Config{Owner: 1, Routes: map[string]string{"chief": "private-a", "therapy": "private-b"}}, db, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	mux := routes(service, http.NotFoundHandler(), "secret")
	for _, auth := range []string{"", "Bearer wrong", "Bearer secret"} {
		r := httptest.NewRequest("GET", "/status", nil)
		r.Header.Set("Authorization", auth)
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, r)
		want := 401
		if auth == "Bearer secret" {
			want = 200
		}
		if w.Code != want || strings.Contains(w.Body.String(), "private-") {
			t.Fatal(w.Code, w.Body.String())
		}
	}
	if !firstFailure(db) || firstFailure(db) {
		t.Fatal("alert deduplication failed")
	}
}

func TestStartupWaitsForTransportOnly(t *testing.T) {
	calls := 0
	check := func(context.Context) error {
		calls++
		if calls == 1 {
			return t3.ErrTransport
		}
		return nil
	}
	if err := startupCheck(t.Context(), check, false); err != nil || calls != 2 {
		t.Fatal(err, calls)
	}
	calls = 0
	if err := startupCheck(t.Context(), check, true); err != t3.ErrTransport || calls != 1 {
		t.Fatal(err, calls)
	}
	if err := startupCheck(t.Context(), func(context.Context) error { return t3.ErrAuth }, false); err != t3.ErrAuth {
		t.Fatal(err)
	}
}
