package t3

import (
	"encoding/json"
	"testing"
)

func TestOpenURLScope(t *testing.T) {
	var p projection
	p.Thread.ID = "t"
	p.Runs = []run{{ThreadID: "t", ID: "r", Status: "completed"}}
	tool := turnItem{Type: "dynamic_tool", ThreadID: "t", RunID: "r", Status: "completed", ToolName: "mobile_links.mobile_open_url", Input: json.RawMessage(`{"url":"https://example.org/"}`)}
	check := func(want bool, items ...turnItem) {
		t.Helper()
		p.TurnItems = items
		r, err := p.result("t", "r")
		if err != nil || (r.OpenURL != "") != want {
			t.Fatal("unexpected navigation decision")
		}
	}
	check(true, tool)
	for _, change := range []func(*turnItem){
		func(i *turnItem) { i.ThreadID = "other" }, func(i *turnItem) { i.RunID = "other" }, func(i *turnItem) { i.ParentItemID = "nested" }, func(i *turnItem) { i.Status = "failed" }, func(i *turnItem) { i.Streaming = true }, func(i *turnItem) { i.ToolName = "other.mobile_open_url" }, func(i *turnItem) { i.Input = json.RawMessage(`{"url":"relative"}`) },
	} {
		x := tool
		change(&x)
		check(false, x)
	}
	x := tool
	x.Input = json.RawMessage(`{"url":"https://example.com"}`)
	check(false, tool, x)
	p.Runs[0].Status = "failed"
	check(false, tool)
}

func TestNavigationScope(t *testing.T) {
	var p projection
	p.Thread.ID = "t"
	p.Runs = []run{{ThreadID: "t", ID: "r", Status: "completed"}}
	tool := turnItem{Type: "dynamic_tool", ThreadID: "t", RunID: "r", Status: "completed", ToolName: "mobile_links.mobile_navigate", Input: json.RawMessage(`{"latitude":0,"longitude":-180}`)}
	check := func(want bool, items ...turnItem) {
		t.Helper()
		p.TurnItems = items
		r, err := p.result("t", "r")
		if err != nil || (r.Navigation != nil) != want {
			t.Fatal("unexpected navigation decision")
		}
	}
	check(true, tool)
	for _, bad := range []string{`{}`, `{"latitude":null,"longitude":1}`, `{"latitude":91,"longitude":1}`, `{"latitude":0,"longitude":181}`, `{"latitude":1e999,"longitude":0}`} {
		x := tool
		x.Input = json.RawMessage(bad)
		check(false, x)
	}
	x := tool
	x.Input = json.RawMessage(`{"latitude":1,"longitude":1}`)
	check(false, tool, x)
	x = tool
	x.RunID = "other"
	check(false, x)
	x = tool
	x.ParentItemID = "nested"
	check(false, x)
	x = tool
	x.Status = "failed"
	check(false, x)
	p.Runs[0].Status = "failed"
	check(false, tool)
}

func TestProbeOnly(t *testing.T) {
	p := projection{TurnItems: []turnItem{{Type: "dynamic_tool", Status: "completed", ToolName: "mobile_links.mobile_can_open_url", Input: json.RawMessage(`{"url":"app://"}`), ThreadID: "t", RunID: "r"}}}
	if link, nav := p.actions("t", "r"); link != "" || nav != nil {
		t.Fatal("probe produced launch")
	}
}
