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
func (f *fakeClient) Wait(_ context.Context, thread, id string, progress bridge.Progress) (bridge.Result, error) {
	f.waits++
	progress("id-1", "checking")
	if thread != "private-planner" || id != "hidden-run" {
		return bridge.Result{Status: "failed"}, nil
	}
	return bridge.Result{MessageID: "last", Status: "completed", Text: "hello\nworld", OpenURL: "https://example.org", Link: "private-link"}, nil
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
	const prompt = "$mobile-voice-message 2026-12-25T12:35+04:00\n\n<voice_context>Navigate to Rome</voice_context>\nhi"
	payload, err := json.Marshal(map[string]string{"commandId": "abc", "messageId": "123", "text": prompt})
	if err != nil {
		t.Fatal(err)
	}
	body := string(payload)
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
	if status != 200 || len(f.sent) != 1 || f.sent[0].Thread != "private-planner" || f.sent[0].Text != prompt || strings.Contains(data, "hidden") {
		t.Fatal("dispatch")
	}
	if decode(t, data)["userMessageId"] != bridge.HistoryID("private-planner", bridge.CommandKey(f.sent[0].ID)) {
		t.Fatal("wrong submitted id")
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
		var heartbeat, progress, final event
		d := json.NewDecoder(w.Body)
		if d.Decode(&heartbeat) != nil || heartbeat != (event{Type: "progress"}) ||
			d.Decode(&progress) != nil || progress != (event{Type: "progress", MessageID: bridge.HistoryID("private-planner", "id-1"), Text: "checking"}) || d.Decode(&final) != nil || final != (event{MessageID: bridge.HistoryID("private-planner", "last"), Type: "completed", Text: "hello\nworld"}) {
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
		var start, update, end event
		if d.Decode(&start) != nil || start.OpenURL != "" || d.Decode(&update) != nil || update.Type != "progress" || update.OpenURL != "" || d.Decode(&end) != nil || end.Type != "completed" || end.OpenURL != "https://example.org" {
			t.Fatal("bad navigation stream")
		}
	}
}

func TestNavigationTerminal(t *testing.T) {
	r := bridge.Result{Status: "completed", Text: "answer", OpenURL: "https://example.org", Navigation: &bridge.Navigation{Latitude: 90, Longitude: -180}}
	for _, tag := range []string{"voice_mode", "mobile_voice"} {
		h := "<" + tag + ">\nNavigate to a place\n</" + tag + ">\n\n"
		for _, body := range []string{"Navigate to the airport", "Please start Yandex Navigator to the airport", "Построй маршрут домой", "Проложи мне маршрут до вокзала"} {
			e := terminal(r, receipt{AllowOpen: true, AllowNavigation: bridge.WantsNavigation(h + body)})
			b, _ := json.Marshal(e)
			if e.OpenURL != "" || !strings.Contains(string(b), `"navigation":{"latitude":90,"longitude":-180}`) {
				t.Fatal(body)
			}
		}
		for _, body := range []string{"Open the link", "Не строй маршрут", "Don't navigate home", "How far is it?", "Please navigate to the park. Cancel."} {
			if bridge.WantsNavigation(h + body) {
				t.Fatal(body)
			}
		}
	}
	if bridge.WantsNavigation("Navigate home") || terminal(r, receipt{}).Navigation != nil {
		t.Fatal("missing explicit request")
	}
	r.Status = "interrupted"
	if terminal(r, receipt{AllowNavigation: true}).Navigation != nil {
		t.Fatal("interrupted")
	}
}

func TestNoWebFallback(t *testing.T) {
	r := bridge.Result{Status: "completed", Text: "unavailable", OpenURL: "https://example.org"}
	if terminal(r, receipt{AllowNavigation: true, AllowOpen: true}).OpenURL != "" {
		t.Fatal("unexpected navigation fallback")
	}
}

func TestSameTurnSteer(t *testing.T) {
	a := setup(t)
	f := &fakeClient{}
	a.client = f
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "phone")
	var id string
	for _, v := range []string{"first", "next", "first"} {
		w := request(a, "POST", "/v1/mobile/bots/planner/messages", `{"commandId":"`+v+`","messageId":"`+v+`","text":"`+v+`"}`, token)
		result := decode(t, w.Body.String())
		if w.Code != 200 || result["queued"] != false || id != "" && result["runId"] != id {
			t.Fatal("inconsistent stream")
		}
		id = result["runId"].(string)
	}
	if len(f.sent) != 2 || !f.sent[0].Steer || !f.sent[1].Steer || f.sent[0].ID == f.sent[1].ID {
		t.Fatal("steer replay")
	}
}
