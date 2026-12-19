package mobile

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func TestStateAndMCP(t *testing.T) {
	a := setup(t)
	a.bundle.Bots[0].ID = "chief"
	a.bundle.Bots[1].ID = "therapy"
	a.routes["chief"] = "one"
	a.routes["therapy"] = "two"
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "device")
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	const path = "/v1/mobile/state"
	if request(a, "GET", path, "", "").Code != 401 || request(a, "PATCH", path, "{}", "").Code != 401 {
		t.Fatal("unauthorized")
	}
	for _, body := range []string{`{}`, `{"speedTenths":21}`, `{"speedTenths":4}`, `{"switchRevision":1}`, `{"botId":"other"}`} {
		if request(a, "PATCH", path, body, token).Code != 422 {
			t.Fatal(body)
		}
	}
	srv := httptest.NewServer(a.Handler())
	defer srv.Close()
	req, _ := http.NewRequestWithContext(ctx, "GET", srv.URL+path, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	d := json.NewDecoder(resp.Body)
	expect := func(want State) {
		t.Helper()
		var got State
		if err := d.Decode(&got); err != nil || got != want {
			t.Fatal(got, err)
		}
	}
	expect(State{15, "chief", 0})
	if request(a, "PATCH", path, `{"speedTenths":19}`, token).Code != 200 {
		t.Fatal("patch")
	}
	expect(State{19, "chief", 0})
	socket := filepath.Join(t.TempDir(), "ctl")
	l, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go a.ServeControl(l)
	x, y := mcp.NewInMemoryTransports()
	ss, err := controlServer(socket).Connect(ctx, x, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer ss.Close()
	c, err := mcp.NewClient(&mcp.Implementation{Name: "test", Version: "1"}, nil).Connect(ctx, y, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	tools, err := c.ListTools(ctx, nil)
	if err != nil || len(tools.Tools) != 2 {
		t.Fatal(err)
	}
	call := func(name string, args map[string]any, bad bool) {
		t.Helper()
		result, err := c.CallTool(ctx, &mcp.CallToolParams{Name: name, Arguments: args})
		if err != nil || result.IsError != bad {
			t.Fatal(name, err, result)
		}
	}
	call("mobile_voice_settings", map[string]any{}, false)
	call("mobile_voice_settings", map[string]any{"speed": 1.55}, true)
	call("mobile_voice_settings", map[string]any{"speed": 2.0}, false)
	expect(State{20, "chief", 0})
	call("mobile_switch_thread", map[string]any{"botId": "unknown"}, true)
	for i := int64(1); i <= 2; i++ {
		call("mobile_switch_thread", map[string]any{"botId": "therapy"}, false)
		expect(State{20, "therapy", i})
	}
	restarted, err := New(a.db, a.bundle, a.routes, nil)
	if err != nil {
		t.Fatal(err)
	}
	got, _, err := restarted.update(Change{})
	if err != nil || got != (State{20, "therapy", 2}) {
		t.Fatal(got, err)
	}
}
