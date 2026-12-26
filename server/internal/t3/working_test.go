package t3

import "testing"

func TestThreadWorking(t *testing.T) {
	var p projection
	p.Thread.ID = "t"
	p.Thread.ActiveProviderThreadID = "a"
	check := func(want bool) {
		t.Helper()
		if got := p.working(); got != want {
			t.Fatalf("working = %v, want %v", got, want)
		}
	}
	check(false)
	p.Runs = []run{{ID: "r", ThreadID: "t", Status: "queued", Ordinal: 2}}
	check(false)
	for _, s := range []string{"preparing", "starting", "running", "waiting"} {
		p.Runs[0].Status = s
		check(true)
	}
	p.RuntimeRequests = []runtimeRequest{{Kind: "permission", Status: "pending"}}
	check(false)
	p.RuntimeRequests[0].Kind = "dynamic_tool_call"
	check(true)
	p.RuntimeRequests = nil
	p.TurnItems = []turnItem{{ThreadID: "t", RunID: "r", Type: "user_input_request", Status: "waiting"}}
	check(false)
	p.Runs[0].Status = "completed"
	p.TurnItems = []turnItem{{ThreadID: "t", RunID: "r", Type: "subagent", Status: "running"}}
	check(true)
	p.Runs = append(p.Runs, run{ID: "old", ThreadID: "t", Status: "rolled_back", Ordinal: 1})
	p.TurnItems[0].RunID = "old"
	check(false)
	p.TurnItems = []turnItem{{ThreadID: "t", RunID: "r", Type: "dynamic_tool", Status: "running", Input: []byte(`{"persistent":true}`)}}
	check(false)
	p.ProviderThreads = []historyProviderThread{{ID: "other", PendingBackgroundTasks: []backgroundTask{{TaskID: "1", Kind: "subagent"}}}}
	check(false)
	p.ProviderThreads[0].ID = "a"
	check(true)
	for _, kind := range []string{"command", "monitor"} {
		task := &p.ProviderThreads[0].PendingBackgroundTasks[0]
		*task = backgroundTask{TaskID: "1", Kind: kind}
		check(false)
		task.Awaited = true
		check(true)
		task.NeedsUserAction = true
		check(false)
	}
	p.ProviderThreads[0].PendingBackgroundTasks = []backgroundTask{{TaskID: "1", Kind: "background_task"}}
	check(true)
	for _, status := range []string{"failed", "cancelled", "interrupted", "rolled_back"} {
		p.Runs[0].Status = status
		check(false)
	}
}
