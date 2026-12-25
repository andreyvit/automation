package mobile

import (
	"encoding/json"
	"net/http/httptest"
	"os"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
)

func fixture(t *testing.T, name string) string {
	t.Helper()
	raw, err := os.ReadFile("../../testdata/mobile/" + name + ".json")
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}
func setup(t *testing.T) *API {
	db, err := bolt.Open(t.TempDir()+"/state.db", 0600, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	var b Bundle
	if err = json.Unmarshal([]byte(fixture(t, "config-response")), &b); err != nil {
		t.Fatal(err)
	}
	routes := map[string]string{}
	for _, bot := range b.Bots {
		routes[bot.ID] = "private-" + bot.ID
	}
	a, err := New(db, b, routes, nil)
	if err != nil {
		t.Fatal(err)
	}
	return a
}
func request(a *API, method, path, body, token string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	w := httptest.NewRecorder()
	a.Handler().ServeHTTP(w, r)
	return w
}
func decode(t *testing.T, s string) map[string]any {
	t.Helper()
	var d map[string]any
	if json.Unmarshal([]byte(s), &d) != nil {
		t.Fatal("invalid JSON")
	}
	return d
}

const enroll = "/v1/mobile/enroll"
const config = "/v1/mobile/config"

func TestSwiftEnrollment(t *testing.T) {
	a := setup(t)
	raw := fixture(t, "enroll-request")
	req := decode(t, raw)
	a.Mint()
	a.code = strings.ReplaceAll(req["code"].(string), "-", "")
	w := request(a, "POST", enroll, raw, "")
	if w.Code != 200 || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatal(w.Code)
	}
	got := decode(t, w.Body.String())
	want := decode(t, fixture(t, "enroll-response"))
	token, ok := got["skirosToken"].(string)
	if !ok || len(token) != 64 {
		t.Fatal("missing token")
	}
	want["skirosToken"] = token
	if !reflect.DeepEqual(got, want) {
		t.Fatal("enrollment must return only credentials")
	}
	if request(a, "POST", enroll, raw, "").Code != 401 {
		t.Fatal("replay")
	}
	restarted, err := New(a.db, a.bundle, a.routes, nil)
	if err != nil {
		t.Fatal(err)
	}
	w = request(restarted, "GET", config, "", token)
	want = decode(t, fixture(t, "config-response"))
	delete(want, "t3BaseURL")
	for _, v := range want["bots"].([]any) {
		bot := v.(map[string]any)
		id := bot["id"].(string)
		bot["routeId"] = a.routeID(id, a.routes[id])
		delete(bot, "threadId")
		delete(bot, "environmentId")
	}
	want["skirosToken"] = token
	if w.Code != 200 || w.Header().Get("Cache-Control") != "no-store" || !reflect.DeepEqual(decode(t, w.Body.String()), want) {
		t.Fatal("bundle mismatch")
	}
	req["code"] = strings.ToLower(strings.ReplaceAll(restarted.Mint(), "-", ""))
	req["installationID"] = strings.ToUpper(req["installationID"].(string))
	body, _ := json.Marshal(req)
	w = request(restarted, "POST", enroll, string(body), "")
	if w.Code != 200 || decode(t, w.Body.String())["installationID"] != req["installationID"] || request(restarted, "GET", config, "", token).Code != 401 {
		t.Fatal("replacement failed")
	}
}
func TestExpiryAndLockout(t *testing.T) {
	a := setup(t)
	now := time.Now()
	a.now = func() time.Time { return now }
	raw := fixture(t, "enroll-request")
	a.Mint()
	a.code = "11111111"
	for i := 1; i <= 5; i++ {
		w := request(a, "POST", enroll, raw, "")
		if i < 5 && w.Code != 401 || i == 5 && (w.Code != 429 || w.Header().Get("Retry-After") == "") {
			t.Fatal(i, w.Code)
		}
	}
	now = now.Add(time.Minute)
	if a.code != "" || request(a, "POST", enroll, raw, "").Code != 401 {
		t.Fatal("locked code resurrected")
	}
	code := a.Mint()
	now = now.Add(120 * time.Second)
	body := strings.Replace(raw, decode(t, raw)["code"].(string), code, 1)
	w := request(a, "POST", enroll, body, "")
	if w.Code != 401 || !strings.Contains(w.Body.String(), "expired_code") {
		t.Fatal("expiry")
	}
}
func TestConcurrentUse(t *testing.T) {
	a := setup(t)
	raw := fixture(t, "enroll-request")
	body := strings.Replace(raw, decode(t, raw)["code"].(string), a.Mint(), 1)
	var n atomic.Int32
	var wg sync.WaitGroup
	for range 10 {
		wg.Go(func() {
			if request(a, "POST", enroll, body, "").Code == 200 {
				n.Add(1)
			}
		})
	}
	wg.Wait()
	if n.Load() != 1 {
		t.Fatal(n.Load())
	}
}
func TestMobileIsolation(t *testing.T) {
	a := setup(t)
	for _, path := range []string{"/status", "/hooks/test", "/admin/mobile/enroll-code"} {
		if request(a, "GET", path, "", "").Code != 404 {
			t.Fatal(path)
		}
	}
	if request(a, "GET", "/healthz", "", "").Code != 200 {
		t.Fatal("probe")
	}
	for _, tok := range []string{"", strings.Repeat("a", 64)} {
		if request(a, "GET", config, "", tok).Code != 401 {
			t.Fatal("missing auth")
		}
	}
	raw := fixture(t, "enroll-request")
	for _, bad := range []string{raw + "{}", strings.Replace(raw, decode(t, raw)["code"].(string), "IIII-1111", 1), strings.Replace(raw, decode(t, raw)["installationID"].(string), "bad", 1)} {
		if request(a, "POST", enroll, bad, "").Code != 422 {
			t.Fatal("invalid request accepted")
		}
	}
	if request(a, "POST", enroll, raw, "unexpected").Code != 422 {
		t.Fatal("authorization accepted")
	}
}

func TestInvalidProfile(t *testing.T) {
	a := setup(t)
	b := a.bundle
	a.routes[b.Bots[1].ID] = a.routes[b.Bots[0].ID]
	if _, err := New(a.db, b, a.routes, nil); err == nil {
		t.Fatal("duplicate destination accepted")
	}
}
