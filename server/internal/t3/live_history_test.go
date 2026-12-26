package t3

import (
	"context"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

func TestLiveHistory(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	at := time.Now().UTC()
	var p projection
	p.Thread.ID = "t"
	p.Runs = []run{{ThreadID: "t", ID: "r", Status: "running", UserMessageID: "wake"}}
	p.Messages = []transcriptMessage{{ThreadID: "t", ID: "wake", RunID: "r", CreatedBy: "user", Role: "user", Text: "Automation Server event\nprivate", CreatedAt: at}}
	appendReply := func(id, phase string) {
		p.Messages = append(p.Messages, transcriptMessage{ThreadID: "t", ID: id, RunID: "r", Role: "assistant", CreatedAt: at.Add(time.Duration(len(p.Messages)) * time.Second), Text: id})
		p.TurnItems = append(p.TurnItems, turnItem{ThreadID: "t", MessageID: id, Type: "assistant_message", RunID: "r", Phase: phase, Ordinal: int64(len(p.Messages)), Status: "completed", Text: id})
	}
	appendReply("initial", "commentary")
	frames := make(chan []object)
	ack := make(chan struct{})
	var connections atomic.Int32
	f := setup(t, func(w *wire) {
		connections.Add(1)
		w.expect("orchestration.subscribeThread")
		for {
			select {
			case <-ctx.Done():
				return
			case items := <-frames:
				if items == nil {
					return
				}
				w.chunk(items...)
				w.expect("Ack")
				select {
				case ack <- struct{}{}:
				case <-ctx.Done():
					return
				}
			}
		}
	})
	out := make(chan bridge.HistorySnapshot)
	done := make(chan error, 1)
	go func() { done <- f.client.WatchHistory(ctx, "t", out) }()
	send := func(items ...object) {
		// Freeze the records the fixture can return to a concurrent bounded read.
		q := p
		q.Messages = slices.Clone(p.Messages)
		q.TurnItems = slices.Clone(p.TurnItems)
		q.Runs = slices.Clone(p.Runs)
		f.bounded.Store(&q)
		select {
		case frames <- items:
		case <-ctx.Done():
			t.Fatal("no subscription")
		}
		select {
		case <-ack:
		case <-ctx.Done():
			t.Fatal("no ack")
		}
	}
	receive := func(count int, newID string) {
		t.Helper()
		select {
		case snap := <-out:
			var ids []string
			if newID != "" {
				ids = []string{bridge.HistoryID("t", newID)}
			}
			if snap.Working != p.working() || len(snap.Messages) != count || !slices.Equal(snap.NewAssistantIDs, ids) {
				t.Fatal(snap)
			}
			for _, m := range snap.Messages {
				if m.RawRunID != "r" || (m.Role != "assistant" && m.Text != "steer") {
					t.Fatal(m)
				}
			}
		case err := <-done:
			t.Fatal(err)
		case <-ctx.Done():
			t.Fatal("no snapshot")
		}
	}
	event := func(kind string, v any) object {
		return object{"kind": "event", "event": object{"type": kind, "threadId": "t", "payload": v}}
	}
	send(object{"kind": "snapshot", "projection": p})
	// Drain more than the server's in-flight limit while the phone isn't reading.
	for range 10 {
		send(event("turn-item.updated", turnItem{ThreadID: "t", Type: "tool_call"}))
	}
	receive(1, "")
	if connections.Load() != 1 {
		t.Fatal("tool refresh")
	}
	appendReply("progress", "commentary")
	send(event("turn-item.updated", p.TurnItems[1]), event("message.updated", p.Messages[2]))
	receive(2, "progress")
	p.Runs[0].Status = "completed"
	appendReply("final", "final_answer")
	send(event("run.updated", p.Runs[0]), event("turn-item.updated", p.TurnItems[2]))
	receive(3, "final")
	p.Messages[3].Text = "edited"
	send(event("message.updated", p.Messages[3]))
	receive(3, "")
	appendReply("next", "final_answer")
	send(event("turn-item.updated", p.TurnItems[3]))
	receive(4, "next")
	appendReply("correction", "final_answer")
	p.Messages[5].CreatedAt = at.Add(-time.Hour)
	send(event("message.updated", p.Messages[5]))
	receive(5, "")
	appendReply("resync", "final_answer")
	send(object{"kind": "snapshot", "projection": p})
	receive(6, "")
	appendReply("history-only", "final_answer")
	send(event("run.updated", p.Runs[0]))
	receive(7, "")
	rows, err := f.client.History(ctx, "t")
	if err != nil || len(rows) != 7 || rows[1].Text != "initial" {
		t.Fatal(rows, err)
	}
	if connections.Load() != 1 {
		t.Fatal("extra subscription")
	}
	// The read for A already sees B and C. B's delayed event still proves
	// it was new, but a subsequent edit to C is outside the read's sequence.
	seqEvent := func(seq int64, kind string, v any) object {
		e := event(kind, v)
		e["sequence"] = seq
		return e
	}
	appendReply("A", "final_answer")
	appendReply("B", "final_answer")
	appendReply("C", "final_answer")
	f.boundedSequence.Store(110)
	send(seqEvent(80, "turn-item.updated", p.TurnItems[7]))
	receive(10, "A")
	send(seqEvent(100, "turn-item.updated", p.TurnItems[8]))
	receive(10, "B")
	p.Messages[10].Text = "edited C"
	f.boundedSequence.Store(120)
	send(seqEvent(120, "message.updated", p.Messages[10]))
	receive(10, "")

	// A streaming turn can start before the human steers. The transcript
	// timestamp stays at its start even when it settles after the steer.
	for n, source := range []string{"live-item", "live-message", "baseline-item"} {
		id := source
		appendReply(id, "final_answer")
		i := &p.TurnItems[len(p.TurnItems)-1]
		i.Streaming = true
		m := len(p.Messages) - 1
		p.Messages[m].Streaming = source == "live-message"
		if source == "baseline-item" {
			send(object{"kind": "snapshot", "projection": p})
			receive(10+2*n, "")
		} else {
			reads := f.boundedReads.Load()
			for range 3 {
				if source == "live-item" {
					send(event("turn-item.updated", i))
				} else {
					send(event("message.updated", p.Messages[m]))
				}
			}
			select {
			case <-time.After(120 * time.Millisecond):
			case <-ctx.Done():
				t.Fatal(ctx.Err())
			}
			if f.boundedReads.Load() != reads {
				t.Fatal("token caused a history read")
			}
		}
		steer := transcriptMessage{ID: "steer-" + id, ThreadID: "t", RunID: "r", Role: "user", CreatedBy: "user", CreatedAt: p.Messages[m].CreatedAt.Add(time.Second), Text: "$mobile-voice-message 2026-12-25T18:32+00:00\n\n<voice_context>The user has not heard the previous answer.</voice_context>\nsteer"}
		p.Messages = append(p.Messages, steer)
		send(event("message.updated", steer))
		receive(11+2*n, "")
		i.Streaming = false
		p.Messages[m].Streaming = false
		send(event("turn-item.updated", i))
		receive(12+2*n, id)
	}
	// The transcript stays identical while a delegate starts and settles.
	p.TurnItems = append(p.TurnItems, turnItem{ThreadID: "t", RunID: "r", Type: "subagent", Status: "running"})
	send(event("turn-item.updated", p.TurnItems[len(p.TurnItems)-1]))
	receive(16, "")
	p.TurnItems[len(p.TurnItems)-1].Status = "completed"
	send(event("turn-item.updated", p.TurnItems[len(p.TurnItems)-1]))
	receive(16, "")
	p.ProviderThreads = []historyProviderThread{{ID: "a", PendingBackgroundTasks: []backgroundTask{{Kind: "subagent", TaskID: "child"}}}}
	send(event("provider-thread.updated", p.ProviderThreads[0]))
	receive(16, "")
	p.ProviderThreads = []historyProviderThread{{ID: "a"}}
	send(event("provider-thread.updated", p.ProviderThreads[0]))
	receive(16, "")
	close(frames)
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("expected EOF")
		}
	case <-ctx.Done():
		t.Fatal("stuck")
	}
	f.contract(t)
}
