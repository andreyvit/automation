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
		func(i *turnItem) { i.ThreadID = "other" }, func(i *turnItem) { i.RunID = "other" }, func(i *turnItem) { i.ParentItemID = "nested" }, func(i *turnItem) { i.Status = "failed" }, func(i *turnItem) { i.Streaming = true }, func(i *turnItem) { i.ToolName = "other.mobile_open_url" }, func(i *turnItem) { i.Input = json.RawMessage(`{"url":"http://example.org"}`) },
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
