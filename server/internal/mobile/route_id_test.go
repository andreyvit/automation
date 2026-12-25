package mobile

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"image"
	"image/jpeg"
	"strings"
	"testing"
)

type pinnedClient struct {
	fakeClient
	env string
}

func (f *pinnedClient) RouteEnvironment(string) string { return f.env }

func TestRoutePin(t *testing.T) {
	a := setup(t)
	f := &pinnedClient{env: "paired-environment"}
	a.client = f
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	get := func() string {
		w := request(a, "GET", config, "", token)
		if w.Code != 200 || strings.Contains(w.Body.String(), "private-planner") || strings.Contains(w.Body.String(), f.env) && f.env != "" {
			t.Fatal("config disclosure")
		}
		var b Bundle
		if json.Unmarshal(w.Body.Bytes(), &b) != nil {
			t.Fatal("bad config")
		}
		for _, bot := range b.Bots {
			if bot.ID == "planner" {
				return bot.RouteID
			}
		}
		t.Fatal("missing bot")
		return ""
	}
	id := get()
	if id == "" || id == a.routeID("other", a.routes["planner"]) {
		t.Fatal("missing bot binding")
	}
	a.bundle.Bots[0].Name = "Renamed"
	restarted, err := New(a.db, a.bundle, a.routes, f)
	if err != nil {
		t.Fatal(err)
	}
	a = restarted
	if get() != id {
		t.Fatal("changed after restart")
	}
	var b bytes.Buffer
	if err := jpeg.Encode(&b, image.NewGray(image.Rect(0, 0, 1, 1)), nil); err != nil {
		t.Fatal(err)
	}
	const path = "/v1/mobile/bots/planner/messages"
	post := func(extra string, status int, code string) {
		w := request(a, "POST", path, `{"commandId":"pending","messageId":"one","text":"Photo attached.","imageJPEGBase64":"`+base64.StdEncoding.EncodeToString(b.Bytes())+`"`+extra+`}`, token)
		if w.Code != status || !strings.Contains(w.Body.String(), code) {
			t.Fatalf("want %d %s got %d", status, code, w.Code)
		}
	}
	pin := `,"routeId":"` + id + `"`
	for _, bad := range []string{"null", "false", `""`, `" "`, `"short"`} {
		post(`,"routeId":`+bad, 422, "invalid_request")
	}
	post(pin+pin, 422, "invalid_request")
	f.env = "replacement"
	post(pin, 409, "route_changed")
	f.env = ""
	if get() != "" {
		t.Fatal("pin without pairing")
	}
	post(pin, 409, "route_changed")
	f.env = "paired-environment"
	a.routes["planner"] = "https://remote.example#private-planner"
	post(pin, 409, "route_changed")
	a.routes["planner"] = "other-thread"
	post(pin, 409, "route_changed")
	if len(f.sent) != 0 {
		t.Fatal("sent before validation")
	}
	if err := a.db.View(func(tx *bolt.Tx) error {
		if tx.Bucket(receipts) != nil {
			t.Fatal("reserved before validation")
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	fresh := `,"routeId":"` + get() + `"`
	post(fresh, 200, "runId")
	post(fresh, 200, "runId")
	post("", 200, "runId")
	if len(f.sent) != 1 || f.sent[0].Thread != "other-thread" || len(f.sent[0].Photos) != 1 {
		t.Fatal("replay or wrong destination")
	}
	a.routes["planner"] = "private-planner"
	post(fresh, 409, "route_changed")
	post(pin, 409, "command_conflict")
	delete(a.routes, "planner")
	post(pin, 404, "unknown_bot")
}
