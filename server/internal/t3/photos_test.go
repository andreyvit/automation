package t3

import (
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
	"testing"
)

func TestPhotoActive(t *testing.T) {
	c := bridge.PhotoCall{RunKey: "key", Limit: 3}
	b, _ := json.Marshal(c)
	p := projection{Runs: []run{{ID: "r", ThreadID: "t", Status: "running"}}, TurnItems: []turnItem{{Type: "dynamic_tool", Status: "running", ToolName: "mobile_photos.mobile_recent_photos", Input: b, ThreadID: "t", RunID: "r"}}}
	if !p.photoActive("t", "r", c) || p.photoActive("t", "other", c) || p.photoActive("t", "r", bridge.PhotoCall{RunKey: "old"}) {
		t.Fatal("binding")
	}
	p.TurnItems[0].RunID = "other"
	if p.photoActive("t", "r", c) {
		t.Fatal("other run")
	}
	p.TurnItems[0].RunID = "r"
	p.Runs[0].Status = "completed"
	if p.photoActive("t", "r", c) {
		t.Fatal("expired")
	}
}

func TestProbeOnly(t *testing.T) {
	call := bridge.PhotoCall{URL: "app://", RunKey: "one"}
	b, _ := json.Marshal(call)
	p := projection{Runs: []run{{ID: "r", ThreadID: "t", Status: "running"}}, TurnItems: []turnItem{{Type: "dynamic_tool", Status: "running", ToolName: "mobile_links.mobile_can_open_url", Input: b, ThreadID: "t", RunID: "r"}}}
	if !p.photoActive("t", "r", call) {
		t.Fatal("probe rejected")
	}
	call.URL = "other:"
	if p.photoActive("t", "r", call) {
		t.Fatal("wrong URL")
	}
	p.TurnItems[0].Status = "completed"
	if link, nav := p.actions("t", "r"); link != "" || nav != nil {
		t.Fatal("probe produced launch")
	}
}
