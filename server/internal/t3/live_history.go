package t3

import (
	"context"
	"encoding/json"
	"slices"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

// Only message evidence can nominate a new reply. Completion can expose an
// earlier nominee, but a run change or a newly paged row alone proves nothing.
type historyChange struct {
	baseline  *historyWindow
	candidate string
	streaming bool
	sequence  int64
}

func historyEvent(thread string, item streamItem) (historyChange, bool, error) {
	e := item.Event
	var change historyChange
	if e.ThreadID != thread {
		return change, false, ErrProtocol
	}
	switch e.Type {
	case "message.updated":
		var m transcriptMessage
		if json.Unmarshal(e.Payload, &m) != nil || m.ThreadID != thread || m.ID == "" {
			return change, false, ErrProtocol
		}
		if m.Role == "assistant" {
			change.candidate = bridge.HistoryID(thread, m.ID)
			change.streaming = m.Streaming
		} else if m.Streaming {
			return change, false, nil
		}
		return change, m.Role == "user" && m.human() || m.Role == "assistant" && m.Notification == nil, nil
	case "runtime-request.updated", "provider-thread.updated", "thread.provider-switched", "run.background-work-cancelled":
		return change, true, nil
	case "turn-item.updated":
		var i turnItem
		if json.Unmarshal(e.Payload, &i) != nil || i.ThreadID != thread {
			return change, false, ErrProtocol
		}
		if i.workSignal() {
			return change, true, nil
		}
		if i.ParentItemID != "" {
			return change, false, nil
		}
		if i.Type == "assistant_message" && (i.Streaming || i.Status == "completed") {
			change.streaming = i.Streaming
			change.candidate = bridge.HistoryID(thread, i.MessageID)
		}
		return change, i.Type == "assistant_message" || i.Type == "user_message", nil
	case "run.updated", "run.created":
		var r run
		if json.Unmarshal(e.Payload, &r) != nil || r.ThreadID != thread {
			return change, false, ErrProtocol
		}
		return change, true, nil
	case "thread.deleted":
		return change, false, ErrRejected
	}
	return change, false, nil
}

func (ws *socket) readHistoryEvents(ctx context.Context, thread string, out chan<- historyChange) error {
	id, err := ws.request(ctx, "orchestration.subscribeThread", object{"threadId": thread, "acceptBoundedSnapshot": true})
	if err != nil {
		return err
	}
	initial, stop := context.WithTimeout(ctx, 30*time.Second)
	defer stop()
	readCtx := initial
	var sequence int64
	ready := false
	for {
		f, err := ws.receive(readCtx, id)
		if err != nil {
			return err
		}
		if f.Tag != "Chunk" || len(f.Values) == 0 {
			return ErrProtocol
		}
		if err := ws.write(ctx, object{"_tag": "Ack", "requestId": id}); err != nil {
			return err
		}
		for _, raw := range f.Values {
			var item struct {
				streamItem
				SnapshotSequence, Sequence int64
				HistoryCursor              string
			}
			if json.Unmarshal(raw, &item) != nil {
				return ErrProtocol
			}
			var change historyChange
			switch item.Kind {
			case "snapshot":
				if item.Projection.Thread.ID != thread {
					return ErrProtocol
				}
				ready = true
				readCtx = ctx
				stop()
				sequence = item.SnapshotSequence
				change.baseline = &historyWindow{Projection: item.Projection, HistoryCursor: item.HistoryCursor}
			case "event":
				if !ready {
					return ErrProtocol
				}
				if item.Sequence != 0 && item.Sequence <= sequence {
					continue
				}
				sequence = max(sequence, item.Sequence)
				var relevant bool
				change, relevant, err = historyEvent(thread, item.streamItem)
				change.sequence = item.Sequence
				if err != nil {
					return err
				}
				if !relevant {
					continue
				}
			case "synchronized":
				continue
			default:
				return ErrProtocol
			}
			select {
			case out <- change:
			case <-ctx.Done():
				return ctx.Err()
			}
		}
	}
}

// A bounded read can include a reply whose event is still in transit.
// Only events up to this read's sequence can identify it as new.
type aheadReply struct {
	through int64
	floor   time.Time
}

type historyRead struct {
	working  bool
	question *bridge.Question
	sequence int64
	rows     []bridge.HistoryMessage
	err      error
}

func (c *Client) WatchHistory(ctx context.Context, thread string, out chan<- bridge.HistorySnapshot) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	ws, err := c.connect(ctx)
	if err != nil {
		return err
	}
	defer ws.CloseNow()
	changes := make(chan historyChange, 32)
	done := make(chan error, 1)
	go func() { done <- ws.readHistoryEvents(ctx, thread, changes) }()

	var previous []bridge.HistoryMessage
	seen := map[string]bool{}
	ahead := map[string]aheadReply{}
	// Keep the watermark from when each message arrived. A later steer
	// can be visible before the assistant's run completes.
	pending := map[string]time.Time{}
	streaming := map[string]bool{}
	var newest time.Time
	var timer <-chan time.Time
	var result chan historyRead
	var baseline *historyWindow
	var readingBaseline, dirty bool
	var send chan<- bridge.HistorySnapshot
	var snapshot bridge.HistorySnapshot
	for {
		// Keep draining the subscription during HTTP reads and phone writes.
		if result == nil && send == nil && dirty && timer == nil {
			delay := 75 * time.Millisecond
			if baseline != nil {
				delay = 0
			}
			timer = time.After(delay)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-done:
			return err
		case change := <-changes:
			if change.streaming {
				if change.candidate != "" {
					streaming[change.candidate] = true
				}
				continue
			}
			dirty = true
			if b := change.baseline; b != nil {
				baseline = b
				send = nil
				clear(pending)
				clear(seen)
				clear(ahead)
				clear(streaming)
				for _, i := range b.Projection.TurnItems {
					if i.Type == "assistant_message" && i.ThreadID == thread && i.ParentItemID == "" && i.Streaming {
						streaming[bridge.HistoryID(thread, i.MessageID)] = true
					}
				}
				newest = time.Time{}
				for _, m := range b.Projection.Messages {
					id := bridge.HistoryID(thread, m.ID)
					if m.Streaming || streaming[id] {
						streaming[id] = true
					} else {
						seen[id] = true
						if m.CreatedAt.After(newest) {
							newest = m.CreatedAt
						}
					}
				}
			} else if id := change.candidate; id != "" {
				if early, ok := ahead[id]; ok && change.sequence > 0 && change.sequence <= early.through {
					pending[id] = early.floor
					delete(ahead, id)
				} else if _, ok := pending[id]; !ok && !seen[id] {
					pending[id] = newest
				}
			}
		case <-timer:
			timer = nil
			dirty = false
			readingBaseline = baseline != nil
			result = make(chan historyRead, 1)
			go func(b *historyWindow, ch chan<- historyRead) {
				readCtx, stop := context.WithTimeout(ctx, 12*time.Second)
				defer stop()
				var r historyRead
				if b == nil {
					b = &historyWindow{}
				}
				r.rows, r.err = c.readHistory(readCtx, thread, ws.environment, b)
				r.working = b.Projection.working()
				r.question, _ = b.Projection.nextQuestion()
				r.sequence = b.SnapshotSequence
				ch <- r
			}(baseline, result)
			baseline = nil
		case r := <-result:
			result = nil
			if baseline != nil {
				continue // Superseded by a resync.
			}
			if r.err != nil {
				return r.err
			}
			ids := []string{}
			latest := newest
			nextAhead := map[string]aheadReply{}
			for _, m := range r.rows {
				at, _ := time.Parse(time.RFC3339Nano, m.CreatedAt)
				floor, nominated := pending[m.ID]
				if !readingBaseline && m.Role == "assistant" {
					if nominated {
						if streaming[m.ID] || !at.Before(floor) {
							ids = append(ids, m.ID)
						}
					} else if early, ok := ahead[m.ID]; ok {
						nextAhead[m.ID] = early
					} else if !seen[m.ID] && r.sequence > 0 {
						nextAhead[m.ID] = aheadReply{through: r.sequence, floor: newest}
					}
				}
				if at.After(latest) {
					latest = at
				}
				seen[m.ID] = true
				delete(pending, m.ID)
			}
			newest = latest
			ahead = nextAhead
			if readingBaseline || r.working != snapshot.Working || len(ids) > 0 || !slices.Equal(previous, r.rows) || !sameQuestion(snapshot.Question, r.question) {
				previous = r.rows
				snapshot = bridge.HistorySnapshot{Working: r.working, Question: r.question, Messages: r.rows, NewAssistantIDs: ids}
				send = out
			}
		case send <- snapshot:
			send = nil
		}
	}
}
