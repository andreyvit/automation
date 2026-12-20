package mobile

import (
	"context"
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
	"strings"
	"testing"
)

type fakeClient struct {
	sent  []bridge.Message
	waits int
}

func (f *fakeClient) Submit(_ context.Context, m bridge.Message) (string, error) {
	f.sent = append(f.sent, m)
	return "hidden-run", nil
}
func (f *fakeClient) Wait(_ context.Context, thread, id string) (bridge.Result, error) {
	f.waits++
	if thread != "private-planner" || id != "hidden-run" {
		return bridge.Result{Status: "failed"}, nil
	}
	return bridge.Result{Status: "completed", Text: "hello\nworld", OpenURL: "https://example.org", Link: "private-link"}, nil
}
func TestMessageRouting(t *testing.T) {
	a := setup(t)
	f := &fakeClient{}
	a.client = f
	issue := func(device string) string {
		a.Mint()
		tok, status, _, _ := a.redeem(a.code, device)
		if status != 200 {
			t.Fatal(status)
		}
		return tok
	}
	token := issue("one")
	const path = "/v1/mobile/bots/planner/"
	const body = `{"commandId":"abc","messageId":"123","text":"hi"}`
	post := func(body, token string) (int, string) {
		w := request(a, "POST", path+"messages", body, token)
		return w.Code, w.Body.String()
	}
	if status, _ := post(body, ""); status != 401 {
		t.Fatal(status)
	}
	if status, _ := post(strings.Replace(body, "{", `{"threadId":"other",`, 1), token); status != 422 {
		t.Fatal(status)
	}
	status, data := post(body, token)
	if status != 200 || len(f.sent) != 1 || f.sent[0].Thread != "private-planner" || strings.Contains(data, "hidden") {
		t.Fatal("dispatch")
	}
	if s, x := post(body, token); s != 200 || x != data || len(f.sent) != 1 {
		t.Fatal("duplicate dispatch")
	}
	if s, _ := post(strings.Replace(body, "hi", "changed", 1), token); s != 409 {
		t.Fatal(s)
	}
	stream := path + "runs/" + decode(t, data)["runId"].(string)
	for range 2 {
		w := request(a, "GET", stream, "", token)
		if w.Code != 200 || w.Header().Get("Content-Type") != "application/x-ndjson" {
			t.Fatal(w.Code)
		}
		var progress, final event
		d := json.NewDecoder(w.Body)
		if d.Decode(&progress) != nil || progress.Type != "progress" || d.Decode(&final) != nil || final != (event{Type: "completed", Text: "hello\nworld"}) {
			t.Fatal("missing terminal")
		}
	}
	if request(a, "GET", stream, "", issue("two")).Code != 404 || request(a, "GET", strings.Replace(stream, "planner", "journal", 1), "", token).Code != 404 {
		t.Fatal("cross-route read")
	}
	a.routes["planner"] = "different"
	if request(a, "GET", stream, "", token).Code != 404 || f.waits != 2 {
		t.Fatal("route change")
	}
	if s, _ := post(body, token); s != 409 {
		t.Fatal("rerouted retry")
	}
}

func TestVoiceOpenStream(t *testing.T) {
	a := setup(t)
	a.client = &fakeClient{}
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "phone")
	const path = "/v1/mobile/bots/planner/"
	w := request(a, "POST", path+"messages", `{"commandId":"open","messageId":"x","text":"<mobile_voice>\nInstructions\n</mobile_voice>\n\nOpen the link"}`, token)
	stream := path + "runs/" + decode(t, w.Body.String())["runId"].(string)
	for range 2 {
		d := json.NewDecoder(request(a, "GET", stream, "", token).Body)
		var start, end event
		if d.Decode(&start) != nil || start.OpenURL != "" || d.Decode(&end) != nil || end.Type != "completed" || end.OpenURL != "https://example.org" {
			t.Fatal("bad navigation stream")
		}
	}
}
