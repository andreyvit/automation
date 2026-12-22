package main

import (
	"context"
	"errors"
	"testing"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/mobile"
	"github.com/andreyvit/automation/server/internal/t3"
)

type routeProbe struct {
	submitted, waited string
	err               error
}

func (p *routeProbe) Submit(_ context.Context, m bridge.Message) (string, error) {
	p.submitted = m.Thread
	return "run", p.err
}
func (p *routeProbe) Wait(_ context.Context, thread, run string, progress bridge.Progress) (bridge.Result, error) {
	p.waited = thread
	return bridge.Result{}, p.err
}

func TestSplitDestinations(t *testing.T) {
	local, _ := t3.New("http://127.0.0.1:3773", "session.json")
	const remote = "https://notebook.example#chief-id"
	const therapy = "thread:import:therapy-id"
	routes := map[string]string{"chief": remote, "therapy": therapy}
	d, err := resolve(routes, local, t.TempDir())
	if err != nil || d[remote].client == local || d[therapy].client != local {
		t.Fatal("wrong clients", err)
	}
	offline := errors.New("offline")
	mac, server := &routeProbe{err: offline}, &routeProbe{}
	d[remote] = destination{mac, d[remote].thread}
	d[therapy] = destination{server, d[therapy].thread}
	for _, key := range []string{remote, therapy, "unconfigured"} {
		_, err := d.Submit(t.Context(), bridge.Message{Thread: key})
		_, waitErr := d.Wait(t.Context(), key, "run", nil)
		want := map[string]error{remote: offline, therapy: nil, "unconfigured": t3.ErrRejected}[key]
		if err != want || waitErr != want {
			t.Fatal("unexpected fallback", err, waitErr)
		}
	}
	if mac.submitted != "chief-id" || mac.waited != "chief-id" || server.submitted != therapy || server.waited != therapy {
		t.Fatal("wrong thread")
	}
	for _, target := range []string{"http://notebook#id", "https://notebook", "https://notebook#", "https://notebook/path#id", "bad#id"} {
		if _, err := resolve(map[string]string{"chief": target}, local, t.TempDir()); err == nil {
			t.Fatal("invalid destination accepted")
		}
	}
}

func TestMobileOnlyRoutes(t *testing.T) {
	var c config
	c.Bot.Routes = map[string]string{"chief": "https://acrux.example#chief", "therapy": "therapy"}
	c.Mobile = &mobile.Bundle{Bots: []mobile.BotProfile{{ID: "chief"}, {ID: "therapy"}, {ID: "automation-mobile"}}}
	const target = "https://acrux.example#mcp:launch:demo"
	c.MobileRoutes = map[string]string{"automation-mobile": target}
	routes, err := c.destinations()
	if err != nil || len(routes) != 3 || len(c.Bot.Routes) != 2 || routes["automation-mobile"] != target {
		t.Fatal("route separation")
	}
	d, err := resolve(routes, nil, t.TempDir())
	if err != nil || d[target].thread != "mcp:launch:demo" || d[target].client != d[routes["chief"]].client {
		t.Fatal("shared remote")
	}
	for _, id := range []string{"chief", "unlisted"} {
		c.MobileRoutes[id] = target
		if _, err := c.destinations(); err == nil {
			t.Fatal("unexpected route")
		}
		delete(c.MobileRoutes, id)
	}
}
