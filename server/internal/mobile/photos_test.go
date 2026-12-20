package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
	"image"
	"image/jpeg"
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
