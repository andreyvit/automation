package mobile

import (
	"context"
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
	"testing"
)

type historyClient struct{ fakeClient }

func (h *historyClient) History(ctx context.Context, target string) ([]bridge.HistoryMessage, error) {
	if target != "private-planner" {
		return nil, context.Canceled
	}
	return []bridge.HistoryMessage{{ID: "a", Role: "user", Text: "Hi", CreatedAt: "2026-12-21T01:00:00Z"}}, nil
}
func TestHistoryWire(t *testing.T) {
	a := setup(t)
	a.client = &historyClient{}
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "synthetic")
	const path = "/v1/mobile/bots/planner/messages"
	if request(a, "GET", path, "", "").Code != 401 || request(a, "GET", "/v1/mobile/bots/unknown/messages", "", token).Code != 404 {
		t.Fatal("history scope")
	}
	w := request(a, "GET", path, "", token)
	var body struct{ Messages []map[string]string }
	if w.Code != 200 || w.Header().Get("Cache-Control") != "no-store" || json.Unmarshal(w.Body.Bytes(), &body) != nil || len(body.Messages) != 1 {
		t.Fatal("history response")
	}
	m := body.Messages[0]
	if len(m) != 4 || m["id"] != "a" || m["role"] != "user" || m["text"] != "Hi" || m["createdAt"] != "2026-12-21T01:00:00Z" {
		t.Fatal("history schema")
	}
}
