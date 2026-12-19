package main

import (
	"context"
	"errors"
	"testing"

	"github.com/andreyvit/automation/server/internal/bridge"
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
func (p *routeProbe) Wait(_ context.Context, thread, run string) (bridge.Result, error) {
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
		_, waitErr := d.Wait(t.Context(), key, "run")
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
