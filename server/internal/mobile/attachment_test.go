package mobile

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/jpeg"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDirectPhoto(t *testing.T) {
	a := setup(t)
	if err := a.Diagnostics(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	f := &fakeClient{}
	a.client = f
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	var b bytes.Buffer
	if err := jpeg.Encode(&b, image.NewGray(image.Rect(0, 0, 10, 10)), nil); err != nil {
		t.Fatal(err)
	}
	const metadata = "private-camera-marker"
	photo := append([]byte{255, 216, 255, 254, 0, byte(2 + len(metadata))}, metadata...)
	photo = append(photo, b.Bytes()[2:]...)
	enc := base64.StdEncoding.EncodeToString
	const path = "/v1/mobile/bots/planner/messages"
	const text = "$mobile-voice-message 2026-12-25T12:35+04:00\n\nPhoto attached."
	body := func(s string) string {
		m := map[string]string{"commandId": "c", "messageId": "m", "text": text, "imageJPEGBase64": s}
		data, _ := json.Marshal(m)
		return string(data)
	}
	good := body(enc(photo))
	if request(a, "POST", path, good, "").Code != 401 {
		t.Fatal("missing auth")
	}
	huge := bytes.Clone(photo)
	i := bytes.Index(huge, []byte{255, 192})
	if i < 0 {
		t.Fatal("missing SOF")
	}
	copy(huge[i+5:], []byte{0x10, 0, 0x10, 0})
	for _, bad := range []string{body(""), body("!!"), body(enc(photo) + "\n"), body(enc(huge)), body(enc([]byte("not jpeg"))), body(enc(photo[:len(photo)-8])), body(enc(make([]byte, maxJPEG+1))), strings.Replace(good, "{", `{"imageJPEGBase64":"`+enc(photo)+`",`, 1), strings.Replace(good, `"`+enc(photo)+`"`, "null", 1)} {
		if w := request(a, "POST", path, bad, token); w.Code != 422 {
			t.Fatalf("invalid image status %d", w.Code)
		}
	}
	w := request(a, "POST", path, strings.ReplaceAll(good, "/", `\/`), token)
	if w.Code != 200 || len(f.sent) != 1 {
		t.Fatal("dispatch", w.Code)
	}
	m := f.sent[0]
	if m.Thread != "private-planner" || !m.Steer || m.Text != text || len(m.Photos) != 1 || m.Photos[0].MIME != "image/jpeg" || !bytes.Equal(m.Photos[0].Data, photo) {
		t.Fatal("incorrect attachment")
	}
	if retry := request(a, "POST", path, good, token); retry.Code != 200 || retry.Body.String() != w.Body.String() {
		t.Fatal("retry")
	}
	for _, other := range []string{body(enc(b.Bytes())), strings.Replace(good, `"imageJPEGBase64":"`+enc(photo)+`",`, "", 1)} {
		if request(a, "POST", path, other, token).Code != 409 {
			t.Fatal("changed image")
		}
	}
	if len(f.sent) != 1 {
		t.Fatal("duplicate")
	}
	paths, _ := filepath.Glob(filepath.Join(a.dir, "*.json"))
	if len(paths) == 0 {
		t.Fatal("missing diagnostics")
	}
	for _, path := range append(paths, a.db.Path()) {
		raw, err := os.ReadFile(path)
		if err != nil || bytes.Contains(raw, []byte(metadata)) || bytes.Contains(raw, []byte(enc(photo)[:48])) || bytes.Contains(raw, []byte("photo.jpg")) {
			t.Fatal("attachment data persisted")
		}
	}
}
