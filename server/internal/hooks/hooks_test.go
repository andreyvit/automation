package hooks

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"go.etcd.io/bbolt"
)

const secret = "01234567890123456789012345678901"
const good = `{"item":12,"ready":true,"title":"{{body.other}}"}`

func routes() map[string]Route {
	a := Route{Secret: secret, TaskID: "scheduled-task:task-1", Token: "test_token", Fields: map[string]string{"item": "integer", "ready": "boolean", "title": "string"}}
	b := a
	b.TaskID = "task-2"
	return map[string]Route{"build": a, "other": b}
}
func openDB(t *testing.T, path string) *bbolt.DB {
	t.Helper()
	db, err := bbolt.Open(path, 0600, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}
func signed(path, body string, offset time.Duration) *http.Request {
	r := httptest.NewRequest("POST", path, strings.NewReader(body))
	ts := fmt.Sprint(time.Now().Add(offset).Unix())
	mac := hmac.New(sha256.New, []byte(secret))
	fmt.Fprintf(mac, "POST\n%s\n%s\nevent1\n%s", path, ts, body)
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set("X-Hook-ID", "event1")
	r.Header.Set("X-Hook-Timestamp", ts)
	r.Header.Set("X-Hook-Signature", fmt.Sprintf("%x", mac.Sum(nil)))
	return r
}
func check(t *testing.T, h http.Handler, r *http.Request, want int) {
	t.Helper()
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != want || w.Body.Len() != 0 {
		t.Errorf("%s got %d %q, want %d", r.URL, w.Code, w.Body.String(), want)
	}
}
func TestForward(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		body, _ := io.ReadAll(r.Body)
		if r.Method != "POST" || r.URL.RequestURI() != "/api/hooks/scheduled-task%3Atask-1/test_token" || string(body) != good || r.Header.Get("Content-Type") != "application/json" || r.Header.Get("X-Hook-Signature") != "" || r.Header.Get("Authorization") != "" {
			t.Error("incorrect forwarded request")
		}
		w.WriteHeader(202)
		io.WriteString(w, `{"deliveryId":"del-1"}`)
	}))
	defer srv.Close()
	path := filepath.Join(t.TempDir(), "db")
	db := openDB(t, path)
	h, err := New(srv.URL, routes(), db)
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	var accepted atomic.Int32
	for range 12 {
		wg.Go(func() {
			r := signed("/hooks/build", good, 0)
			r.Header.Set("Authorization", "private")
			w := httptest.NewRecorder()
			h.ServeHTTP(w, r)
			switch w.Code {
			case 202:
				accepted.Add(1)
			case 409:
			default:
				t.Errorf("status %d", w.Code)
			}
		})
	}
	wg.Wait()
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	h, err = New(srv.URL, routes(), openDB(t, path))
	if err != nil {
		t.Fatal(err)
	}
	check(t, h, signed("/hooks/build", good, time.Second), 409)
	if calls.Load() != 1 || accepted.Load() != 1 {
		t.Fatal("expected one delivery")
	}
}
func TestReject(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { t.Error("unexpected delivery") }))
	defer srv.Close()
	db := openDB(t, filepath.Join(t.TempDir(), "db"))
	h, err := New(srv.URL, routes(), db)
	if err != nil {
		t.Fatal(err)
	}
	const path = "/hooks/build"
	for _, body := range []string{"null", "[]", "{}", good + good, `{"item":1,` + good[1:], strings.Replace(good, "title", "other", 1), good[:len(good)-1] + `,"extra":0}`, strings.Replace(good, "true", "null", 1), strings.Replace(good, "true", "1", 1), strings.Replace(good, "12", "1.00000000000000001", 1), strings.Replace(good, "12", "9007199254740992", 1), strings.Replace(good, "12", `"12"`, 1)} {
		check(t, h, signed(path, body, 0), 400)
	}
	for _, offset := range []time.Duration{-6 * time.Minute, 6 * time.Minute} {
		check(t, h, signed(path, good, offset), 401)
	}
	check(t, h, signed(path+"?x", good, 0), 404)
	check(t, h, signed("/hooks/missing", good, 0), 404)
	r := signed(path, good, 0)
	r.URL.Path = "/hooks/other"
	check(t, h, r, 401)
	r = signed(path, good, 0)
	r.Body = io.NopCloser(strings.NewReader(good + " "))
	check(t, h, r, 401)
	r = signed(path, good, 0)
	r.Header.Add("X-Hook-ID", "duplicate")
	check(t, h, r, 401)
	r = signed(path, good, 0)
	r.Method = "GET"
	check(t, h, r, 405)
	r = signed(path, good, 0)
	r.Header.Set("Content-Type", "text/plain")
	check(t, h, r, 415)
	r = signed(path, strings.Repeat(" ", maxBody+1), 0)
	r.ContentLength = -1
	check(t, h, r, 413)
	db.Close()
	check(t, h, signed(path, good, 0), 503)
}
func TestUncertainDelivery(t *testing.T) {
	for _, code := range []int{307, 202, 500} {
		t.Run(fmt.Sprint(code), func(t *testing.T) {
			var calls atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				w.Header().Set("Location", "/elsewhere")
				w.WriteHeader(code)
				io.WriteString(w, `{"error":"private"}`)
			}))
			defer srv.Close()
			h, err := New(srv.URL, routes(), openDB(t, filepath.Join(t.TempDir(), "db")))
			if err != nil {
				t.Fatal(err)
			}
			check(t, h, signed("/hooks/build", good, 0), 502)
			check(t, h, signed("/hooks/build", good, 0), 409)
			if calls.Load() != 1 {
				t.Error("unexpected retry")
			}
		})
	}
}
func TestConfig(t *testing.T) {
	db := openDB(t, filepath.Join(t.TempDir(), "db"))
	for _, base := range []string{"http://example.org", "http://127.0.0.1/path", "http://user@127.0.0.1", "http://127.0.0.1?x"} {
		if _, err := New(base, routes(), db); err == nil {
			t.Error(base)
		}
	}
	for _, bad := range []Route{{secret, "../other", "token", map[string]string{}}, {secret, "task", "token?a", map[string]string{}}, {"short", "task", "token", map[string]string{}}, {secret, "task", "token", map[string]string{"x": "any"}}} {
		if _, err := New("http://127.0.0.1", map[string]Route{"test": bad}, db); err == nil {
			t.Error("accepted invalid route")
		}
	}
}

func TestReplayExpiryAndRouteIsolation(t *testing.T) {
	db := openDB(t, filepath.Join(t.TempDir(), "db"))
	h := &handler{db: db}
	for _, name := range []string{"build", "other"} {
		if err := h.reserve(name, "same", time.Now().Unix()); err != nil {
			t.Fatal(err)
		}
	}
	// Move only the build reservation into the past.
	if err := db.Update(func(tx *bbolt.Tx) error {
		b := tx.Bucket([]byte("hooks.expiry"))
		key := sha256.Sum256([]byte("build/same"))
		c := b.Cursor()
		for k, _ := c.First(); k != nil; k, _ = c.Next() {
			if bytes.Equal(k[8:], key[:]) {
				if err := c.Delete(); err != nil {
					return err
				}
				return b.Put(append(make([]byte, 8), key[:]...), nil)
			}
		}
		return errors.New("missing expiry")
	}); err != nil {
		t.Fatal(err)
	}
	// A request that was valid before waiting on the writer lock cannot
	// reuse the expired reservation once it too has expired.
	if err := h.reserve("build", "same", time.Now().Add(-skew-time.Second).Unix()); err != errExpired {
		t.Fatalf("expired signature replay accepted: %v", err)
	}
	if err := h.reserve("build", "same", time.Now().Unix()); err != nil {
		t.Fatal(err)
	}
	if err := h.reserve("other", "same", time.Now().Unix()); err != errReplay {
		t.Fatalf("other route lost protection: %v", err)
	}
}
