package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
	"image"
	"image/jpeg"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type phoneClient struct{ fakeClient }

func (f *phoneClient) PhotoActive(_ context.Context, thread, id string, c bridge.PhotoCall) bool {
	return thread == "private-planner" && id == "hidden-run"
}
func TestPhotoExchange(t *testing.T) {
	a := setup(t)
	a.client = &phoneClient{}
	a.routes["chief"] = "private-planner"
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	a.Mint()
	other, _, _, _ := a.redeem(a.code, "two")
	w := request(a, "POST", "/v1/mobile/bots/chief/messages", `{"commandId":"test","messageId":"x","text":"<mobile_voice>\nVoice\n</mobile_voice>\n\nShow recent photos"}`, token)
	key := decode(t, w.Body.String())["runId"].(string)
	path := "/v1/mobile/photo-requests?runId=" + key
	if request(a, "GET", path, "", other).Code != 404 || request(a, "GET", path, "", "").Code != 401 {
		t.Fatal("poll scope")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	if a.fetch(ctx, bridge.PhotoCall{RunKey: key, AssetID: "unknown"}).Error == "" {
		t.Fatal("unlisted")
	}
	var jpegData bytes.Buffer
	jpeg.Encode(&jpegData, image.NewRGBA(image.Rect(0, 0, 3, 3)), nil)
	id := ""
	for n := range 2 {
		ch := make(chan PhotoReply, 1)
		call := bridge.PhotoCall{RunKey: key, AssetID: id}
		go func() { ch <- a.fetch(ctx, call) }()
		got := request(a, "GET", path, "", token)
		var q photoRequest
		if json.Unmarshal(got.Body.Bytes(), &q) != nil || q.ID == "" || n == 0 && q.Pixels != 320 || n == 1 && (q.Asset != "opaque" || q.Pixels != 1600) {
			t.Fatal("bad request")
		}
		b, _ := json.Marshal(PhotoReply{ID: q.ID, Assets: []Asset{{ID: "opaque", Created: time.Now(), JPEG: jpegData.Bytes()}}})
		post := func(tok string) int { return request(a, "POST", "/v1/mobile/photo-replies", string(b), tok).Code }
		if post(other) != 404 || post(token) != 204 || post(token) != 404 {
			t.Fatal("reply scope")
		}
		out := <-ch
		if len(out.Assets) != 1 || out.Assets[0].ID == "opaque" || !bytes.Equal(out.Assets[0].JPEG, jpegData.Bytes()) {
			t.Fatal("bad reply")
		}
		id = out.Assets[0].ID
	}
}
func TestExpiryRestart(t *testing.T) {
	dir := t.TempDir()
	now := time.Now().UTC()
	start := func() *API {
		a := setup(t)
		a.now = func() time.Time { return now }
		if err := a.Diagnostics(dir); err != nil {
			t.Fatal(err)
		}
		return a
	}
	a := start()
	a.record(receipt{Bot: "chief", MessageHash: "hash", Start: now}, "run", "submit", "hello "+a.bundle.JevKey+" password: sentinel")
	files := func() []string { f, _ := filepath.Glob(filepath.Join(dir, "mobile-diagnostics", "*.json")); return f }
	b, _ := os.ReadFile(files()[0])
	if strings.Contains(string(b), "sentinel") || strings.Contains(string(b), a.bundle.JevKey) || !strings.Contains(string(b), "hello") {
		t.Fatal("redaction")
	}
	now = now.Add(71 * time.Hour)
	a = start()
	a.record(receipt{Bot: "chief", MessageHash: "hash", Start: now}, "run", "completed", "reply")
	now = now.Add(time.Hour)
	start()
	if len(files()) != 1 {
		t.Fatal("expiry")
	}
	b, _ = os.ReadFile(files()[0])
	if !strings.Contains(string(b), "reply") {
		t.Fatal("wrong deletion")
	}
}

func TestURLProbe(t *testing.T) {
	a := setup(t)
	f := &phoneClient{}
	a.client = f
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	a.Mint()
	other, _, _, _ := a.redeem(a.code, "two")
	w := request(a, "POST", "/v1/mobile/bots/planner/messages", `{"commandId":"probe","messageId":"probe","text":"<mobile_voice>\nVoice\n</mobile_voice>\n\nCheck if my app is installed"}`, token)
	key := decode(t, w.Body.String())["runId"].(string)
	if !strings.Contains(f.sent[0].Text, key) {
		t.Fatal("missing run binding")
	}
	path := "/v1/mobile/photo-requests?runId=" + key
	poll := func(tok string) *httptest.ResponseRecorder {
		r := httptest.NewRequest("GET", path, nil)
		r.Header.Set("Authorization", "Bearer "+tok)
		r.Header.Set("X-Mobile-Probes", "1")
		w := httptest.NewRecorder()
		a.Handler().ServeHTTP(w, r)
		return w
	}
	if request(a, "GET", path, "", token).Code != 404 || poll(other).Code != 404 {
		t.Fatal("legacy or wrong device")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if a.fetch(ctx, bridge.PhotoCall{RunKey: key}).Error == "" {
		t.Fatal("photo access")
	}
	for _, status := range []string{"available", "unavailable", "unknown"} {
		ch := make(chan PhotoReply, 1)
		go func() { ch <- a.fetch(ctx, bridge.PhotoCall{RunKey: key, URL: "demo://"}) }()
		q := poll(token)
		m := decode(t, q.Body.String())
		if len(m) != 3 || m["type"] != "canOpenURL" || m["url"] != "demo://" {
			t.Fatal("probe shape")
		}
		post := func(tok, value string) int {
			return request(a, "POST", "/v1/mobile/photo-replies", `{"requestId":"`+m["requestId"].(string)+`","status":"`+value+`"}`, tok).Code
		}
		if post(other, status) != 404 || post(token, "bad") != 422 || post(token, status) != 204 || post(token, status) != 404 {
			t.Fatal("probe response")
		}
		if (<-ch).Status != status {
			t.Fatal("status mismatch")
		}
	}
	if strings.Contains(a.redact("try custom:private-value or tg://private-value"), "private-value") {
		t.Fatal("URL in diagnostics")
	}
}
