package mobile

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type mockApple func(*http.Request) (*http.Response, error)

func (f mockApple) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestUrgent(t *testing.T) {
	a := setup(t)
	dir := t.TempDir()
	write := func(name string, b []byte) {
		if err := os.WriteFile(filepath.Join(dir, name), b, 0600); err != nil {
			t.Fatal(err)
		}
	}
	sender := strings.Repeat("b", 64)
	write("alerts.token", []byte(sender))
	write("apns.json", []byte(`{"keyId":"test","teamId":"test"}`))
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	raw, _ := x509.MarshalPKCS8PrivateKey(key)
	write("apns.p8", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: raw}))
	if err := a.ConfigurePush(dir); err != nil {
		t.Fatal(err)
	}
	const id = "00000000-0000-0000-0000-000000000001"
	const other = "00000000-0000-0000-0000-000000000002"
	issue := func(id string) string { a.Mint(); token, _, _, _ := a.redeem(a.code, id); return token }
	phone, second := issue(id), issue(other)
	const path = "/v1/mobile/devices/"
	const post = "/v1/mobile/page"
	reg := strings.ReplaceAll(fixture(t, "device-registration"), "com.andreyvit.AutomationMobile", "com.tarantsov.automation.mobile")
	check := func(method, path, body, token string, status int) map[string]any {
		t.Helper()
		w := request(a, method, path, body, token)
		if w.Code != status {
			t.Fatalf("%s expected %d got %d", path, status, w.Code)
		}
		return decode(t, w.Body.String())
	}
	check("GET", config, "", sender, 403)
	check("POST", post, "{}", phone, 403)
	check("POST", post, "{}", "", 401)
	check("PUT", path+id, reg, second, 403)
	check("PUT", path+id, reg, sender, 403)
	check("PUT", path+id, strings.Replace(reg, "sandbox", "other", 1), phone, 422)
	check("PUT", path+id, reg, phone, 200)
	check("PUT", path+id, strings.Replace(reg, "2026", "2025", 1), phone, 409)
	check("PUT", path+other, reg, second, 200)
	calls := 0
	p := &provider{dir: dir, client: &http.Client{Transport: mockApple(func(r *http.Request) (*http.Response, error) {
		calls++
		b, _ := io.ReadAll(r.Body)
		obj := decode(t, string(b))
		aps := obj["aps"].(map[string]any)
		if aps["category"] != "URGENT_BOT_ALERT" || aps["interruption-level"] != "time-sensitive" || obj["deepLink"] != "automationmobile://bot/planner?alert="+obj["alertId"].(string) || obj["pageId"] != r.Header.Get("apns-collapse-id") || obj["level"] != "W" || obj["threadId"] != nil || obj["environmentId"] != nil || r.URL.Host != "api.sandbox.push.apple.com" || r.Header.Get("apns-priority") != "10" || r.Header.Get("apns-topic") != "com.tarantsov.automation.mobile" || !strings.HasPrefix(r.Header.Get("Authorization"), "bearer ") {
			t.Fatal("invalid APNs request")
		}
		status := 200
		if calls == 2 {
			status = 400
		}
		return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(`{"reason":"BadDeviceToken"}`))}, nil
	})}}
	a.push.send = p.send
	alert := func(id, level string) string {
		raw, _ := json.Marshal(map[string]any{"alertId": id, "botId": "planner", "title": "Urgent", "body": "Action", "ttlSeconds": 60, "level": level})
		return string(raw)
	}
	check("POST", post, alert("a", "critical"), sender, 422)
	send := func(id string, status int) map[string]any {
		return check("POST", post, alert(id, "W"), sender, status)
	}
	if send("a", 202)["apnsAcceptances"] != float64(1) || send("a", 200)["attempts"] != float64(1) || calls != 1 {
		t.Fatal("deduplication")
	}
	if send("b", 202)["failedCount"] != float64(1) || send("c", 200)["attempts"] != float64(0) || calls != 2 {
		t.Fatal("bad token remained active")
	}
	check("PUT", path+other, reg, second, 200)
	if send("d", 202)["apnsAcceptances"] != float64(1) || calls != 3 || p.expires.Before(time.Now()) {
		t.Fatal("re-registration")
	}
}
