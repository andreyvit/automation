package main

import (
	"encoding/json"
	"io"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type transportFunc func(*http.Request) (*http.Response, error)

func (f transportFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func fakeSender(f transportFunc) sender {
	return sender{readToken: func(string) ([]byte, error) { return []byte("fixture\n"), nil }, transport: f}
}

func TestPagerTools(t *testing.T) {
	const pageID = "abcdef0123456789abcdef0123456789"
	const common = `"alertId":"incident","botId":"chief","title":"By noon","body":"Review","ttlSeconds":600`
	const status = `{"alertId":"incident","pageId":"` + pageID + `","level":"E2","state":"active","escalationBusy":true,"expiresAt":"2026-12-25T10:00:00Z"}`
	for _, tc := range []struct{ name, path, args, want string }{
		{"mobile_page", "page", `{` + common + `}`, `{` + common + `,"level":"W"}`},
		{"mobile_page", "page", `{` + common + `,"level":"E2"}`, ""},
		{"mobile_page_status", "page/status", `{"alertId":"incident"}`, ""},
		{"mobile_page_cancel", "page/cancel", `{"alertId":"incident","reason":"Alex took over","pageId":"` + pageID + `"}`, ""},
		{"mobile_page_cancel", "page/cancel", `{"alertId":"incident","reason":"Resolved"}`, ""},
		{"mobile_urgent_alert", "alerts", `{` + common + `,"environmentId":"env","threadId":"thread"}`, `{` + common + `,"environmentId":"env","threadId":"thread","interruptionLevel":"time-sensitive"}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d := fakeSender(func(r *http.Request) (*http.Response, error) {
				defer r.Body.Close()
				if r.Method != "POST" || r.URL.String() != "http://127.0.0.1:3885/v1/mobile/"+tc.path || r.Header.Get("Authorization") != "Bearer fixture" {
					t.Error("wrong endpoint or sender auth")
				}
				want := tc.want
				if want == "" {
					want = tc.args
				}
				var gotBody, wantBody map[string]any
				if json.NewDecoder(r.Body).Decode(&gotBody) != nil || json.Unmarshal([]byte(want), &wantBody) != nil || !reflect.DeepEqual(gotBody, wantBody) {
					t.Errorf("got %v want %s", gotBody, want)
				}
				reply := status
				if tc.path == "alerts" {
					reply = `{"alertId":"incident","results":[]}`
				}
				return &http.Response{StatusCode: 202, Body: io.NopCloser(strings.NewReader(reply))}, nil
			})
			ctx := t.Context()
			x, y := mcp.NewInMemoryTransports()
			ss, err := newServer(d).Connect(ctx, x, nil)
			if err != nil {
				t.Fatal(err)
			}
			defer ss.Close()
			c, err := mcp.NewClient(&mcp.Implementation{Name: "test", Version: "1"}, nil).Connect(ctx, y, nil)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			list, err := c.ListTools(ctx, nil)
			if err != nil || len(list.Tools) != 4 {
				t.Fatal(err, list)
			}
			result, err := c.CallTool(ctx, &mcp.CallToolParams{Name: tc.name, Arguments: json.RawMessage(tc.args)})
			if err != nil || result.IsError {
				t.Fatal(err, result)
			}
			out, ok := result.StructuredContent.(map[string]any)
			if !ok || out["alertId"] != "incident" || tc.path != "alerts" && (out["pageId"] != pageID || out["escalationBusy"] != true) {
				t.Fatal(out)
			}
		})
	}
}

func TestPagerErrors(t *testing.T) {
	for code, want := range map[int]string{404: "page not found", 409: "page conflict", 422: "invalid fields", 503: "dispatch unknown", 200: "alert ID mismatch"} {
		d := fakeSender(func(r *http.Request) (*http.Response, error) {
			r.Body.Close()
			return &http.Response{StatusCode: code, Body: io.NopCloser(strings.NewReader(`{"alertId":"wrong"}`))}, nil
		})
		_, _, err := d.status(t.Context(), nil, statusInput{AlertID: "incident"})
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%d: %v", code, err)
		}
	}
}

func TestPagerConflicts(t *testing.T) {
	for code, want := range map[string]string{
		"active_page_cancel_first": "cancel the active page before downgrading",
		"page_id_mismatch":         "stale pageId",
	} {
		t.Run(code, func(t *testing.T) {
			d := fakeSender(func(r *http.Request) (*http.Response, error) {
				r.Body.Close()
				body := `{"error":{"code":"` + code + `","message":"ignored"}}`
				return &http.Response{StatusCode: 409, Body: io.NopCloser(strings.NewReader(body))}, nil
			})
			var err error
			if code == "active_page_cancel_first" {
				_, _, err = d.page(t.Context(), nil, pageInput{AlertID: "incident", Level: "W"})
			} else {
				_, _, err = d.cancel(t.Context(), nil, cancelInput{AlertID: "incident", PageID: "abcdef0123456789abcdef0123456789", Reason: "Resolved"})
			}
			if err == nil || !strings.Contains(err.Error(), code) || !strings.Contains(err.Error(), want) {
				t.Fatal(err)
			}
		})
	}
}
