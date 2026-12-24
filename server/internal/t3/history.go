package t3

import (
	"context"
	"crypto/sha256"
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
	ws, err := c.connect(ctx)
	if err != nil {
		return nil, err
	}
	defer ws.CloseNow()
	records, err := ws.projection(ctx, thread, "runs")
	if err != nil {
		return nil, err
	}
	s, err := c.credentials(ctx, ws.environment, "")
	if err != nil {
		return nil, err
	}
	base := "/api/orchestration/threads/" + url.PathEscape(thread)
	read := func(path, query string, out any) error {
		proof, err := s.proof("GET", base+path, s.Token)
		if err != nil {
			return err
		}
		return c.request(ctx, "GET", base+path+query, nil, "", proof, s.Token, out)
	}
	var snap struct {
		Projection    projection
		HistoryCursor string
	}
	if err := read("/bounded", "", &snap); err != nil {
		return nil, fmt.Errorf("snapshot: %w", err)
	}
	p := snap.Projection
	if p.Thread.ID != thread {
		return nil, ErrProtocol
	}
	p.Runs = records.Runs
	cursor := snap.HistoryCursor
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
		if err := read("/history", "?view=conversation&cursor="+url.QueryEscape(cursor), &page); err != nil {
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

func (p projection) history() []bridge.HistoryMessage {
	// Message records carry the author and timestamp. Turn items distinguish a
	// final answer from provider commentary and asynchronous notifications.
	humanRuns := map[string]bool{}
	human := map[string]bool{}
	finals := map[string]turnItem{}
	for _, m := range p.Messages {
		if m.ThreadID == p.Thread.ID && m.Role == "user" && m.CreatedBy == "user" && m.ScheduledTaskID == "" && m.SenderThreadID == "" && m.LinkedSender == nil && m.Notification == nil && !m.WorkflowScript && m.IdleCompaction == nil && m.DelegatedCompletion == nil {
			human[m.ID] = true
			if m.RunID != "" {
				humanRuns[m.RunID] = true
			}
		}
	}
	for _, i := range p.TurnItems {
		if i.ThreadID != p.Thread.ID || i.RunID == "" || i.MessageID == "" || i.Type != "assistant_message" || i.Streaming || i.ParentItemID != "" || i.Status != "completed" || i.Delivery == "async" || i.Phase != "" && i.Phase != "final_answer" {
			continue
		}
		prior := finals[i.RunID]
		if prior.MessageID == "" || i.Phase == "final_answer" && prior.Phase == "" || i.Phase == prior.Phase && i.Ordinal > prior.Ordinal {
			finals[i.RunID] = i
		}
	}
	answers := map[string]string{}
	for _, r := range p.Runs {
		if r.ThreadID == p.Thread.ID && r.Status == "completed" && (human[r.UserMessageID] || humanRuns[r.ID]) {
			best := finals[r.ID]
			answers[best.MessageID] = ""
			if combined := mobileAnswer(p.TurnItems, best); combined != best.Text {
				answers[best.MessageID] = combined
			}
		}
	}
	sort.SliceStable(p.Messages, func(i, j int) bool { return p.Messages[i].CreatedAt.Before(p.Messages[j].CreatedAt) })
	seen := map[string]bool{}
	out := make([]bridge.HistoryMessage, 0, 20)
	for _, m := range p.Messages {
		if seen[m.ID] || m.ID == "" || m.ThreadID != p.Thread.ID || m.Streaming || m.CreatedAt.IsZero() || m.Notification != nil {
			continue
		}
		text := strings.TrimSpace(m.Text)
		answer, isAnswer := answers[m.ID]
		switch {
		case m.Role == "user" && human[m.ID]:
			text = stripVoice(text)
		case m.Role == "assistant" && isAnswer:
			if answer != "" {
				text = strings.TrimSpace(answer)
			}
		default:
			continue
		}
		if text == "" {
			continue
		}
		seen[m.ID] = true
		id := fmt.Sprintf("%x", sha256.Sum256([]byte(m.ThreadID+"\x00"+m.ID)))
		out = append(out, bridge.HistoryMessage{ID: id, Role: m.Role, Text: text, CreatedAt: m.CreatedAt.UTC().Format(time.RFC3339Nano)})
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
	if i.ThreadID != p.Thread.ID || i.ParentItemID != "" || i.MessageID == "" || i.Streaming {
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
