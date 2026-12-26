package t3

import (
	"context"
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
	"testing"
	"time"
)

func pendingQuestion(t *testing.T) projection {
	var p projection
	if err := json.Unmarshal([]byte(`{"thread":{"id":"t"},"runs":[{"id":"r","threadId":"t","status":"waiting"}],
 "nodes":[{"id":"n","threadId":"t","runId":"r"}],
 "runtimeRequests":[{"id":"req","nodeId":"n","status":"pending","kind":"user_input","responseCapability":{"type":"live"}}],
 "turnItems":[{"type":"user_input_request","threadId":"t","runId":"r","status":"waiting","requestId":"req","questions":[{"id":"a","question":"Where?","options":[{"label":"Rome"},{"label":"Oslo"}]},{"id":"b","question":"When?"}]}]}`), &p); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestQuestionEligibility(t *testing.T) {
	p := pendingQuestion(t)
	if q, _ := p.nextQuestion(); q == nil || q.Text != "Where?\nRome, Oslo.\nWhen?" {
		t.Fatal(q)
	}
	if result, _ := p.checkResult("t", "r", true, true); result.Status != "" {
		t.Fatal(result)
	}
	if result, _ := p.runResult("t", "r", true); result.Status != "needs_input" {
		t.Fatal(result)
	}
	p.RuntimeRequests[0].ResponseCapability.Type = "message"
	if q, _ := p.nextQuestion(); q == nil {
		t.Fatal("async question")
	}
	for _, edit := range []func(*projection){
		func(p *projection) { p.RuntimeRequests[0].Kind = "permission" },
		func(p *projection) { p.RuntimeRequests[0].Status = "resolved" },
		func(p *projection) { p.RuntimeRequests[0].ResponseCapability.Type = "not_resumable" },
		func(p *projection) { p.TurnItems[0].Type = "secret_request" },
		func(p *projection) { p.TurnItems[0].ParentItemID = "child" },
		func(p *projection) { p.TurnItems[0].ThreadID = "other" },
		func(p *projection) { p.TurnItems[0].Questions[0].AllowCustomAnswer = new(false) },
		func(p *projection) {
			p.TurnItems[0].Questions[0].MultiSelect = true
			p.TurnItems[0].Questions[0].MinSelections = 2
		},
	} {
		p := pendingQuestion(t)
		edit(&p)
		if q, _ := p.nextQuestion(); q != nil {
			t.Fatal(q)
		}
	}
}

func TestQuestionDispatch(t *testing.T) {
	p := pendingQuestion(t)
	q, _ := p.nextQuestion()
	f := setup(t, func(w *wire) {
		cmd := w.expect("orchestration.dispatchCommand")
		answers, _ := cmd["answers"].(map[string]any)
		if cmd["type"] != "runtime-request.respond" || cmd["threadId"] != "t" || cmd["requestId"] != "req" || answers["a"] != "Oslo tomorrow" || answers["b"] == nil || cmd["decision"] != nil {
			t.Error(cmd)
		}
		w.success(object{"sequence": 12})
	})
	f.bounded.Store(&p)
	if ok, err := f.client.AnswerQuestion(t.Context(), "t", q.RequestID, "Oslo tomorrow"); !ok || err != nil {
		t.Fatal(ok, err)
	}
}

func TestQuestionOnlyLiveChanges(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	p := pendingQuestion(t)
	closed := pendingQuestion(t)
	closed.RuntimeRequests[0].Status = "resolved"
	f := setup(t, func(w *wire) {
		w.expect("orchestration.subscribeThread")
		w.chunk(object{"kind": "snapshot", "projection": p})
		w.expect("Ack")
		w.chunk(object{"kind": "event", "event": object{"type": "runtime-request.updated", "threadId": "t", "payload": closed.RuntimeRequests[0]}})
		w.expect("Ack")
		<-ctx.Done()
	})
	f.bounded.Store(&closed)
	out := make(chan bridge.HistorySnapshot)
	go func() { defer close(out); f.client.WatchHistory(ctx, "t", out) }()
	for _, want := range []bool{true, false} {
		s, ok := <-out
		if !ok || (s.Question != nil) != want || len(s.NewAssistantIDs) != 0 {
			t.Fatal(s)
		}
	}
}

func TestQuestionIdentityIncludesOptionSemantics(t *testing.T) {
	p := pendingQuestion(t)
	q, _ := p.nextQuestion()
	p.TurnItems[0].Questions[0].Options[0].Value = "changed"
	changed, _ := p.nextQuestion()
	if changed.Text != q.Text || changed.RequestID == q.RequestID {
		t.Fatal("reused the previous question")
	}
}
