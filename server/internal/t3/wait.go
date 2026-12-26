package t3

import (
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

type run struct {
	Ordinal                             int64
	ID, ThreadID, UserMessageID, Status string
	SteerWhenReadyRunID                 string
	QueueHeld                           bool
}

type turnItem struct {
	RequestID                                                          string
	Questions                                                          []inputQuestion
	ToolName                                                           string
	Input                                                              json.RawMessage
	MessageID                                                          string
	Type, ThreadID, RunID, ParentItemID, Text, Phase, Status, Delivery string
	Streaming                                                          bool
	Ordinal                                                            int64
}

type runtimeRequest struct {
	ID, NodeID, Status, Kind string
	ResponseCapability       struct{ Type string }
}

type projection struct {
	Messages        []transcriptMessage
	Thread          struct{ ID, ActiveProviderThreadID string }
	ProviderThreads []historyProviderThread
	Runs            []run
	Nodes           []struct{ ID, ThreadID, RunID string }
	RuntimeRequests []runtimeRequest
	TurnItems       []turnItem
}

func (ws *socket) projection(ctx context.Context, thread string, fields ...string) (projection, error) {
	var p projection
	err := ws.call(ctx, "orchestration.getThreadProjection", object{"threadId": thread, "fields": fields}, &p)
	if err == nil && (p.Thread.ID != thread || p.Runs == nil) {
		return projection{}, ErrProtocol
	}
	return p, err
}

func (r runtimeRequest) blocked() bool {
	switch r.Kind {
	case "user_input", "mcp-elicitation", "command", "file-read", "file-change", "permission":
		return r.Status == "pending"
	}
	return false
}

func (i turnItem) blocked() bool {
	switch i.Type {
	case "user_input_request", "approval_request", "secret_request", "feedback_request", "handoff_request", "link_request":
		return i.Status == "waiting"
	}
	return false
}

func (i turnItem) settled(thread, id string) bool {
	return i.Type == "assistant_message" && i.ThreadID == thread && i.RunID == id && i.ParentItemID == "" &&
		!i.Streaming && i.Status == "completed" && strings.TrimSpace(i.Text) != ""
}

func (i turnItem) replaces(best turnItem) bool {
	return i.Delivery != "async" && (i.Phase == "" || i.Phase == "final_answer") &&
		((i.Phase == "final_answer" && best.Phase == "") || (i.Phase == best.Phase && i.Ordinal >= best.Ordinal))
}

// Hold the latest unphased message until another answer supersedes it.
// T3 may replay a live event in a later projection or after a reconnect.
type observer struct {
	thread, run string
	report      bridge.Progress
	seen        map[string]bool
	best        turnItem
}

func (o *observer) observe(i turnItem) {
	if o.report == nil || !i.settled(o.thread, o.run) {
		return
	}
	if i.replaces(o.best) {
		previous := o.best
		o.best = i
		i = previous
	}
	if i.MessageID == "" || i.MessageID == o.best.MessageID || o.seen[i.MessageID] {
		return
	}
	if i.Delivery != "async" && i.Phase != "" && i.Phase != "commentary" && i.Phase != "partial_answer" {
		return
	}
	o.seen[i.MessageID] = true
	o.report(i.MessageID, i.Text)
}

func screenOnly(text string) bool {
	for text != "" {
		body, ok := strings.CutPrefix(text, "<screen_only>")
		if !ok {
			return false
		}
		_, tail, ok := strings.Cut(body, "</screen_only>")
		if !ok {
			return false
		}
		text = strings.TrimSpace(tail)
	}
	return true
}

// Background wakeups can append a display-only final to the same run.
// Keep explicit finals together for Mobile, without promoting progress,
// delegated messages or unphased streaming snapshots to spoken answers.
func mobileAnswer(items []turnItem, best turnItem) string {
	text := strings.TrimSpace(best.Text)
	if best.Phase != "final_answer" || text == "" || !screenOnly(text) {
		return best.Text
	}
	var earlier []turnItem
	for _, i := range items {
		if i.Ordinal < best.Ordinal && i.Phase == "final_answer" && i.Delivery != "async" &&
			i.settled(best.ThreadID, best.RunID) && (i.MessageID == "" || i.MessageID != best.MessageID) {
			earlier = append(earlier, i)
		}
	}
	slices.SortStableFunc(earlier, func(a, b turnItem) int { return cmp.Compare(a.Ordinal, b.Ordinal) })
	var parts []string
	seen := map[string]bool{}
	for _, i := range earlier {
		if i.MessageID != "" && seen[i.MessageID] {
			continue
		}
		seen[i.MessageID] = true
		parts = append(parts, strings.TrimSpace(i.Text))
	}
	return strings.Join(append(parts, text), "\n\n")
}

func (p projection) result(thread, id string) (bridge.Result, error) {
	return p.runResult(thread, id, false)
}

func (p projection) runResult(thread, id string, mobile bool) (bridge.Result, error) {
	return p.checkResult(thread, id, mobile, false)
}
func (p projection) checkResult(thread, id string, mobile, questions bool) (bridge.Result, error) {
	var result bridge.Result
	if p.Thread.ID != thread {
		return result, ErrProtocol
	}
	var target *run
	for i, r := range p.Runs {
		if r.ID == id {
			if target != nil || r.ThreadID != thread {
				return result, ErrProtocol
			}
			target = &p.Runs[i]
		}
	}
	if target == nil {
		return result, fmt.Errorf("%w: run not found in thread", ErrProtocol)
	}
	switch target.Status {
	case "completed":
		result.Status = "completed"
	case "failed":
		result.Status = "failed"
	case "interrupted", "cancelled", "rolled_back":
		result.Status = "interrupted"
	case "preparing", "starting", "running", "waiting", "queued":
		if target.QueueHeld {
			result.Status = "needs_input"
		}
		for _, req := range p.RuntimeRequests {
			if !req.blocked() || (questions && p.supportsQuestion(req.ID)) {
				continue
			}
			for _, node := range p.Nodes {
				if node.ID == req.NodeID && node.RunID == id && node.ThreadID == thread {
					result.Status = "needs_input"
				}
			}
		}
		for _, item := range p.TurnItems {
			if item.ThreadID == thread && item.RunID == id && item.blocked() && !(questions && item.Type == "user_input_request" && p.supportsQuestion(item.RequestID)) {
				result.Status = "needs_input"
			}
		}
	default:
		return result, ErrProtocol
	}
	if result.Status == "completed" {
		// The final answer can precede later commentary. Some providers omit
		// phase. In that case take the latest settled top-level answer only.
		var best turnItem
		for _, item := range p.TurnItems {
			if item.settled(thread, id) && item.replaces(best) {
				best = item
			}
		}
		result.MessageID = best.MessageID
		result.Text = best.Text
		if mobile {
			result.Text = mobileAnswer(p.TurnItems, best)
		}
		result.OpenURL, result.Navigation = p.actions(thread, id)
	}
	return result, nil
}

type streamItem struct {
	Kind       string
	Projection projection
	Event      struct {
		ThreadID, Type, RunID string
		Payload               json.RawMessage
	}
}

// A terminal event and the answer can be in different chunks of one commit.
// Read the committed records when that happens. Never infer the answer from
// the thread's latest message, or poll while work is running.
func (item streamItem) refresh(thread, id string, observer *observer) (bool, error) {
	e := item.Event
	if e.ThreadID != thread || e.Type == "" {
		return false, ErrProtocol
	}
	if e.RunID != "" && e.RunID != id {
		return false, nil
	}
	switch e.Type {
	case "run.updated", "run.created":
		var r run
		if json.Unmarshal(e.Payload, &r) != nil || r.ThreadID != thread || r.ID == "" {
			return false, ErrProtocol
		}
		return r.ID == id && (r.QueueHeld || (r.Status != "running" && r.Status != "starting" && r.Status != "preparing" && r.Status != "queued")), nil
	case "runtime-request.updated":
		var r runtimeRequest
		if json.Unmarshal(e.Payload, &r) != nil {
			return false, ErrProtocol
		}
		return r.blocked(), nil
	case "turn-item.updated":
		var i turnItem
		if json.Unmarshal(e.Payload, &i) != nil {
			return false, ErrProtocol
		}
		observer.observe(i)
		return i.RunID == id && i.blocked(), nil
	}
	return false, nil
}

// Wait subscribes from a fresh snapshot on every call, including after a
// restart. On a disconnect the caller can safely call Wait with the same IDs.
// Canceling ctx tears down the socket and subscription without stopping T3.
func (c *Client) Wait(ctx context.Context, thread, id string, progress bridge.Progress) (bridge.Result, error) {
	var zero bridge.Result
	if strings.TrimSpace(thread) == "" || id == "" {
		return zero, ErrRejected
	}
	ws, err := c.connect(ctx)
	if err != nil {
		return zero, err
	}
	defer ws.CloseNow()
	ws.subscription, err = ws.request(ctx, "orchestration.subscribeThread", object{"threadId": thread, "acceptBoundedSnapshot": true})
	if err != nil {
		return zero, err
	}
	// A socket that only sends heartbeats has not established the stream.
	initial, stop := context.WithTimeout(ctx, 30*time.Second)
	defer stop()
	snapshot := false
	obs := observer{thread: thread, run: id, report: progress, seen: make(map[string]bool)}
	for {
		var f frame
		if len(ws.pending) > 0 {
			f, ws.pending = ws.pending[0], ws.pending[1:]
		} else {
			readCtx := ctx
			if !snapshot {
				readCtx = initial
			}
			f, err = ws.receive(readCtx, ws.subscription)
			if err != nil {
				return zero, err
			}
		}
		if f.Tag != "Chunk" || len(f.Values) == 0 {
			return zero, ErrProtocol
		}
		for _, raw := range f.Values {
			var item streamItem
			if json.Unmarshal(raw, &item) != nil {
				return zero, ErrProtocol
			}
			var p projection
			switch item.Kind {
			case "snapshot":
				stop()
				snapshot = true
				p = item.Projection
				// The bounded history can drop a finished run during downtime.
				// Recover the answer for reconnecting clients. result filters by exact run.
				if p.Thread.ID == thread && !slices.ContainsFunc(p.Runs, func(r run) bool { return r.ID == id }) {
					p, err = ws.projection(ctx, thread, "runs", "turnItems")
					if err != nil {
						return zero, err
					}
				}
			case "event":
				if !snapshot {
					return zero, ErrProtocol
				}
				need, err := item.refresh(thread, id, &obs)
				if err != nil {
					return zero, err
				}
				if !need {
					continue
				}
				p, err = ws.projection(ctx, thread, "runs", "nodes", "runtimeRequests", "turnItems")
				if err != nil {
					return zero, err
				}
			default:
				return zero, ErrProtocol
			}
			result, err := p.checkResult(thread, id, progress != nil, bridge.SupportsQuestions(ctx))
			if err != nil {
				return zero, err
			}
			if progress != nil {
				slices.SortStableFunc(p.TurnItems, func(a, b turnItem) int { return cmp.Compare(a.Ordinal, b.Ordinal) })
				for _, i := range p.TurnItems {
					obs.observe(i)
				}
			}
			if result.Status != "" {
				// T3's v2 reader splits on the first slash and takes both IDs literally.
				result.Link = "t3-thread://v2/" + ws.environment + "/" + thread
				return result, nil
			}
		}
		if err = ws.write(ctx, object{"_tag": "Ack", "requestId": ws.subscription}); err != nil {
			return zero, err
		}
	}
}
