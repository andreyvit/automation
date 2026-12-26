package t3

import (
	"context"
	"fmt"
	"net/url"
	"sort"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

type transcriptMessage struct {
	ID, ThreadID, RunID, Role, CreatedBy, Text, CreationSource, SenderThreadID, ScheduledTaskID string
	CreatedAt                                                                                   time.Time
	Streaming, WorkflowScript                                                                   bool
	Notification, LinkedSender, IdleCompaction, DelegatedCompletion                             any
}

func (c *Client) History(ctx context.Context, thread string) ([]bridge.HistoryMessage, error) {
	env, err := c.environment(ctx)
	if err != nil {
		return nil, err
	}
	return c.readHistory(ctx, thread, env, &historyWindow{})
}

type historyWindow struct {
	SnapshotSequence int64
	Projection       projection
	HistoryCursor    string
}

// A subscription's first snapshot defines the baseline. Page from its cursor
// so a later answer cannot race into that baseline during a slow fetch.
func (c *Client) readHistory(ctx context.Context, thread, env string, snap *historyWindow) ([]bridge.HistoryMessage, error) {
	s, err := c.credentials(ctx, env, "")
	if err != nil {
		return nil, err
	}
	if snap.Projection.Thread.ID == "" {
		if err := c.readHistoryPart(ctx, thread, s, "/bounded", "", snap); err != nil {
			return nil, fmt.Errorf("snapshot: %w", err)
		}
	}
	p := snap.Projection
	if p.Thread.ID != thread {
		return nil, ErrProtocol
	}
	cursor := snap.HistoryCursor
	// T3 retains runs for the current window only. Fetch statuses for older
	// pages only when we actually need to page past that window.
	if cursor != "" && len(p.history()) < 20 {
		ws, err := c.connect(ctx)
		if err != nil {
			return nil, err
		}
		records, err := ws.projection(ctx, thread, "runs")
		ws.CloseNow()
		if err != nil {
			return nil, err
		}
		// Preserve snapshot statuses for runs still active at subscription time.
		known := map[string]bool{}
		for _, r := range p.Runs {
			known[r.ID] = true
		}
		for _, r := range records.Runs {
			if !known[r.ID] {
				p.Runs = append(p.Runs, r)
			}
		}
	}
	// A single page can contain only scheduled work. Bound the total reads
	// and never turn a reconnect into a full transcript download.
	for n := 0; n < 6 && cursor != "" && len(p.history()) < 20; n++ {
		var page struct {
			NextCursor string
			Messages   []transcriptMessage
			Items      []struct {
				Item           historyItem
				SourceThreadID string
			}
		}
		if err := c.readHistoryPart(ctx, thread, s, "/history", "?view=conversation&cursor="+url.QueryEscape(cursor), &page); err != nil {
			return nil, fmt.Errorf("page: %w", err)
		}
		p.Messages = append(p.Messages, page.Messages...)
		for _, row := range page.Items {
			if row.SourceThreadID == thread {
				p.addHistoryItem(row.Item)
			}
		}
		if cursor == page.NextCursor {
			break
		}
		cursor = page.NextCursor
	}
	return p.history(), nil
}

func stripVoice(text string) string {
	body, _ := bridge.VoiceBody(text)
	return strings.TrimSpace(body)
}

func (m transcriptMessage) wake() bool {
	return m.Notification != nil || m.DelegatedCompletion != nil || strings.HasPrefix(strings.TrimSpace(m.Text), "Automation Server event\n")
}

func (m transcriptMessage) human() bool {
	return m.CreatedBy == "user" && m.ScheduledTaskID == "" && m.SenderThreadID == "" && m.LinkedSender == nil && !m.WorkflowScript && m.IdleCompaction == nil && !m.wake() && !strings.EqualFold(strings.TrimSpace(m.Text), "/compact")
}

func (p projection) history() []bridge.HistoryMessage {
	// Wake prompts are private, but their assistant replies belong in chat.
	inputs := map[string]bool{}
	runs := map[string]bool{}
	runFor := map[string]string{}
	visible := map[string]bool{}
	for _, m := range p.Messages {
		if m.ThreadID != p.Thread.ID {
			continue
		}
		if m.Role == "user" && (m.human() || m.wake()) {
			inputs[m.ID] = true
			if m.RunID != "" {
				runs[m.RunID] = true
			}
		}
		if m.Role == "assistant" && !m.Streaming && !m.CreatedAt.IsZero() && strings.TrimSpace(m.Text) != "" {
			visible[m.ID] = true
		}
	}
	for _, i := range p.TurnItems {
		if i.ThreadID != p.Thread.ID {
			continue
		}
		if i.Type == "notification" {
			runs[i.RunID] = true
		}
		if i.Type == "user_message" {
			runFor[i.MessageID] = i.RunID
		}
	}
	eligible := map[string]string{}
	for _, r := range p.Runs {
		if r.ThreadID != p.Thread.ID {
			continue
		}
		if r.UserMessageID != "" {
			if r.Status == "queued" && r.SteerWhenReadyRunID != "" {
				runFor[r.UserMessageID] = r.SteerWhenReadyRunID
			} else if runFor[r.UserMessageID] == "" {
				runFor[r.UserMessageID] = r.ID
			}
		}
		if r.Status != "rolled_back" && (inputs[r.UserMessageID] || runs[r.ID]) {
			eligible[r.ID] = r.Status
		}
	}
	// Explicit finals are independent, even if a wake reused an earlier run.
	// Like Wait, hold only the best pending answer. Superseded unphased
	// messages are progress and retain their own IDs.
	answers := map[string]string{}
	best := map[string]turnItem{}
	for _, i := range p.TurnItems {
		if i.ThreadID != p.Thread.ID || eligible[i.RunID] == "" || i.RunID == "" || i.MessageID == "" || i.Type != "assistant_message" || i.Streaming || i.ParentItemID != "" || i.Status != "completed" {
			continue
		}
		if i.Phase == "commentary" || i.Phase == "partial_answer" || i.Delivery == "async" {
			answers[i.MessageID] = i.RunID
			continue
		}
		if i.Phase == "" || (i.Phase == "final_answer" && eligible[i.RunID] == "completed") {
			answers[i.MessageID] = i.RunID
		}
		if i.replaces(best[i.RunID]) {
			best[i.RunID] = i
		}
	}
	combined := map[string]string{}
	for _, i := range best {
		if eligible[i.RunID] != "completed" {
			delete(answers, i.MessageID)
			continue
		}
		if i.Phase != "final_answer" || !screenOnly(strings.TrimSpace(i.Text)) {
			continue
		}
		// Older item bodies can survive after their transcript records drop out.
		// Only fold those missing bodies into the display-only tail.
		var missing []turnItem
		for _, prior := range p.TurnItems {
			if !visible[prior.MessageID] {
				missing = append(missing, prior)
			}
		}
		combined[i.MessageID] = mobileAnswer(missing, i)
	}
	sort.SliceStable(p.Messages, func(i, j int) bool { return p.Messages[i].CreatedAt.Before(p.Messages[j].CreatedAt) })
	seen := map[string]bool{}
	out := make([]bridge.HistoryMessage, 0, 20)
	for _, m := range p.Messages {
		if seen[m.ID] || m.ID == "" || m.ThreadID != p.Thread.ID || m.Streaming || m.CreatedAt.IsZero() || m.Notification != nil {
			continue
		}
		text := strings.TrimSpace(m.Text)
		runID, isAnswer := answers[m.ID]
		switch {
		case m.Role == "user" && m.human():
			runID = runFor[m.ID]
			text = stripVoice(m.Text)
		case m.Role == "assistant" && isAnswer:
			if answer := combined[m.ID]; answer != "" {
				text = strings.TrimSpace(answer)
			}
		default:
			continue
		}
		if text == "" {
			continue
		}
		seen[m.ID] = true
		if runID == "" {
			runID = m.RunID
		}
		id := bridge.HistoryID(m.ThreadID, m.ID)
		out = append(out, bridge.HistoryMessage{RawRunID: runID, ID: id, Role: m.Role, Text: text, CreatedAt: m.CreatedAt.UTC().Format(time.RFC3339Nano)})
	}
	return out[max(0, len(out)-20):]
}

// Conversation pages carry message bodies on the items themselves.
type historyItem struct {
	turnItem
	CreatedBy, SenderThreadID, ScheduledTaskID string
	LinkedSender, IdleCompaction               any
	WorkflowScript                             bool
	StartedAt, UpdatedAt                       time.Time
}

func (p *projection) addHistoryItem(i historyItem) {
	if i.ThreadID != p.Thread.ID || i.ParentItemID != "" || i.Streaming {
		return
	}
	if i.Type == "notification" {
		p.TurnItems = append(p.TurnItems, i.turnItem)
		return
	}
	if i.MessageID == "" {
		return
	}
	m := transcriptMessage{ID: i.MessageID, ThreadID: i.ThreadID, RunID: i.RunID, Text: i.Text, CreatedAt: i.StartedAt}
	if m.CreatedAt.IsZero() {
		m.CreatedAt = i.UpdatedAt
	}
	switch i.Type {
	case "user_message":
		m.Role = "user"
		m.CreatedBy = i.CreatedBy
		m.SenderThreadID = i.SenderThreadID
		m.ScheduledTaskID = i.ScheduledTaskID
		m.LinkedSender = i.LinkedSender
		m.IdleCompaction = i.IdleCompaction
		m.WorkflowScript = i.WorkflowScript
	case "assistant_message":
		m.Role = "assistant"
	default:
		return
	}
	p.Messages = append(p.Messages, m)
	p.TurnItems = append(p.TurnItems, i.turnItem)
}

func (c *Client) readHistoryPart(ctx context.Context, thread string, s session, path, query string, out any) error {
	base := "/api/orchestration/threads/" + url.PathEscape(thread)

	proof, err := s.proof("GET", base+path, s.Token)
	if err != nil {
		return err
	}
	return c.request(ctx, "GET", base+path+query, nil, "", proof, s.Token, out)
}
