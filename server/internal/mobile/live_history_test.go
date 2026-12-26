package mobile

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

type liveClient struct {
	fakeClient
	updates chan bridge.HistorySnapshot
	stopped chan struct{}
}

func (c *liveClient) WatchHistory(ctx context.Context, target string, out chan<- bridge.HistorySnapshot) error {
	defer close(c.stopped)
	if target != "https://remote#t" {
		return context.Canceled
	}
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case s := <-c.updates:
			select {
			case out <- s:
			case <-ctx.Done():
				return ctx.Err()
			}
		}
	}
}

func TestLiveHistoryWire(t *testing.T) {
	for _, stop := range []string{"disconnect", "revoke"} {
		t.Run(stop, func(t *testing.T) {
			a := setup(t)
			c := &liveClient{updates: make(chan bridge.HistorySnapshot, 3), stopped: make(chan struct{})}
			a.client = c
			a.routes["planner"] = "https://remote#t"
			a.Mint()
			tok, _, _, _ := a.redeem(a.code, "phone")
			const path = "/v1/mobile/bots/planner/messages/live"
			if request(a, "GET", path, "", "").Code != 401 || request(a, "GET", strings.Replace(path, "planner", "missing", 1), "", tok).Code != 404 {
				t.Fatal("scope")
			}
			w := request(a, "POST", strings.TrimSuffix(path, "/live"), `{"commandId":"abc","messageId":"123","text":"hi"}`, tok)
			post := decode(t, w.Body.String())
			if post["userMessageId"] != bridge.HistoryID("t", bridge.CommandKey(c.sent[0].ID)) {
				t.Fatal("remote thread hash")
			}
			c.updates <- bridge.HistorySnapshot{}
			c.updates <- bridge.HistorySnapshot{Working: true, Messages: []bridge.HistoryMessage{{RawRunID: "hidden-run", ID: "a", Role: "assistant", Text: "Hello", CreatedAt: "2026-12-21T01:00:00Z"}}, NewAssistantIDs: []string{"a"}}
			srv := httptest.NewServer(a.Handler())
			defer srv.Close()
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			req, _ := http.NewRequestWithContext(ctx, "GET", srv.URL+path, nil)
			req.Header.Set("Authorization", "Bearer "+tok)
			res, err := srv.Client().Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer res.Body.Close()
			if res.StatusCode != 200 || res.Header.Get("Cache-Control") != "no-store" || res.Header.Get("Content-Type") != "application/x-ndjson" {
				t.Fatal("headers")
			}
			d := json.NewDecoder(res.Body)
			var baseline, snap map[string]any
			if d.Decode(&baseline) != nil || d.Decode(&snap) != nil {
				t.Fatal("stream")
			}
			if len(baseline) != 4 || baseline["working"] != false || snap["working"] != true || baseline["type"] != "snapshot" || len(baseline["messages"].([]any)) != 0 || len(baseline["newAssistantIds"].([]any)) != 0 {
				t.Fatal(baseline)
			}
			m := snap["messages"].([]any)[0].(map[string]any)
			if len(m) != 5 || m["runId"] != post["runId"] || m["id"] != "a" || snap["newAssistantIds"].([]any)[0] != "a" {
				t.Fatal(snap)
			}
			if stop == "revoke" {
				a.Mint()
				a.redeem(a.code, "phone")
				c.updates <- bridge.HistorySnapshot{}
				if err := d.Decode(&snap); err != io.EOF {
					t.Fatalf("revoked: %v", err)
				}
			} else {
				res.Body.Close()
			}
			select {
			case <-c.stopped:
			case <-ctx.Done():
				t.Fatal("watch still active")
			}
		})
	}
}
