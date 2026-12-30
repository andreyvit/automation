package mobile

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/andreyvit/automation/server/internal/bridge"
	bolt "go.etcd.io/bbolt"
)

type lostVoiceReply struct{ fakeClient }

func (f *lostVoiceReply) Submit(ctx context.Context, m bridge.Message) (string, error) {
	// T3 saw the command, but the server never got its run ID.
	f.fakeClient.Submit(ctx, m)
	return "", context.DeadlineExceeded
}

func TestVoiceRetryAcrossRestarts(t *testing.T) {
	a := setup(t)
	first := &lostVoiceReply{}
	a.client = first
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	const prompt = "$mobile-voice-message 2026-12-25T12:35+04:00\n\n<voice_context>Rome</voice_context>\n  Привет!\n"
	data, err := json.Marshal(map[string]string{
		"commandId": "voice", "messageId": "original", "text": prompt,
		"routeId": a.routeID("planner", a.routes["planner"]),
	})
	if err != nil {
		t.Fatal(err)
	}
	frozen := string(data)
	post := func(body string, status int, code string) string {
		t.Helper()
		w := request(a, "POST", "/v1/mobile/bots/planner/messages", body, token)
		if w.Code != status || code != "" && decode(t, w.Body.String())["error"].(map[string]any)["code"] != code {
			t.Fatalf("want %d %s, got %d %s", status, code, w.Code, w.Body)
		}
		return w.Body.String()
	}
	restart := func() *fakeClient {
		t.Helper()
		path := a.db.Path()
		if err := a.db.Close(); err != nil {
			t.Fatal(err)
		}
		db, err := bolt.Open(path, 0600, nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { db.Close() })
		client := &fakeClient{}
		a, err = New(db, a.bundle, a.routes, client)
		if err != nil {
			t.Fatal(err)
		}
		return client
	}
	conflicts := func() {
		t.Helper()
		post(strings.Replace(frozen, "Rome", "Paris", 1), 409, "command_conflict")
		post(strings.Replace(frozen, "original", "other", 1), 409, "command_conflict")
	}

	post(frozen, 503, "dispatch_unavailable")
	if len(first.sent) != 1 || first.sent[0].ID == "" || first.sent[0].Text != prompt {
		t.Fatal("expected one frozen voice command")
	}
	retry := restart()
	conflicts()
	accepted := post(frozen, 200, "")
	if len(retry.sent) != 1 || retry.sent[0].ID != first.sent[0].ID || retry.sent[0].Text != prompt || retry.sent[0].Thread != first.sent[0].Thread {
		t.Fatal("retry must submit the same command to the same thread exactly once")
	}

	receipt := decode(t, accepted)
	run, _ := receipt["runId"].(string)
	if run == "" || receipt["userMessageId"] != bridge.HistoryID("private-planner", bridge.CommandKey(first.sent[0].ID)) {
		t.Fatal("missing run or wrong recovered user message")
	}

	// The phone lost the 200. The saved receipt must suffice without T3.
	replay := restart()
	conflicts()
	if post(frozen, 200, "") != accepted || len(replay.sent) != 0 {
		t.Fatal("expected identical receipt without another Submit")
	}
}
