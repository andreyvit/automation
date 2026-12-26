package t3

import "encoding/json"

type historyProviderThread struct {
	ID, AppThreadID        string
	PendingBackgroundTasks []backgroundTask
}

type backgroundTask struct {
	TaskID, Kind             string
	Awaited, NeedsUserAction bool
}

func (i turnItem) workSignal() bool {
	switch i.Type {
	case "subagent", "dynamic_tool", "user_input_request", "approval_request", "secret_request", "feedback_request", "handoff_request", "link_request":
		return true
	}
	return false
}

// Follow T3's derivePendingBackgroundWork and backgroundWorkHoldsCompletion.
// A parent can finish speaking before its delegated work ends. An unattended
// server, task monitor or approval prompt shouldn't keep the phone beeping.
func (p projection) working() bool {
	for _, req := range p.RuntimeRequests {
		if req.blocked() {
			return false
		}
	}
	var latest run
	active := false
	rolledBack := map[string]bool{}
	for _, r := range p.Runs {
		if r.ThreadID != p.Thread.ID {
			continue
		}
		if r.Ordinal >= latest.Ordinal {
			latest = r
		}
		switch r.Status {
		case "preparing", "starting", "running", "waiting":
			if !r.QueueHeld {
				active = true
			}
		case "rolled_back":
			rolledBack[r.ID] = true
		}
	}
	background := false
	for _, i := range p.TurnItems {
		if i.ThreadID != p.Thread.ID || rolledBack[i.RunID] {
			continue
		}
		if i.blocked() {
			return false
		}
		if i.Status != "pending" && i.Status != "running" && i.Status != "waiting" {
			continue
		}
		switch i.Type {
		case "subagent":
			background = true
		case "dynamic_tool":
			var input struct{ Persistent bool }
			_ = json.Unmarshal(i.Input, &input)
			if !input.Persistent {
				background = true
			}
		}
	}
	if active {
		return true
	}
	if latest.Status != "completed" {
		return false
	}
	for _, provider := range p.ProviderThreads {
		if provider.AppThreadID != "" && provider.AppThreadID != p.Thread.ID {
			continue
		}
		if id := p.Thread.ActiveProviderThreadID; id != "" && provider.ID != id {
			continue
		}
		for _, task := range provider.PendingBackgroundTasks {
			if task.TaskID == "" {
				continue
			}
			if task.NeedsUserAction {
				return false
			}
			if task.Awaited || task.Kind == "subagent" || task.Kind == "background_task" {
				background = true
			}
		}
	}
	return background
}
