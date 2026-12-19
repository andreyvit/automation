package t3

import (
	"context"
	"crypto/sha256"
	"fmt"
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
	p, err := ws.projection(ctx, thread, "messages", "turnItems", "runs")
	if err != nil {
		return nil, err
	}
	return p.history(), nil
}

func stripVoice(text string) string {
	if strings.HasPrefix(text, "<voice_mode>\nReply for eyes-free listening.") {
		if _, body, ok := strings.Cut(text, "\n</voice_mode>\n\n"); ok {
			return strings.TrimSpace(body)
		}
	}
	return strings.TrimSpace(text)
}

func (p projection) history() []bridge.HistoryMessage {
	// Message records carry the author and timestamp. Turn items distinguish a
	// final answer from provider commentary and asynchronous notifications.
	human := map[string]bool{}
	finals := map[string]turnItem{}
	for _, m := range p.Messages {
		if m.ThreadID == p.Thread.ID && m.Role == "user" && m.CreatedBy == "user" && m.ScheduledTaskID == "" && m.SenderThreadID == "" && m.LinkedSender == nil && m.Notification == nil && !m.WorkflowScript && m.IdleCompaction == nil && m.DelegatedCompletion == nil {
			human[m.ID] = true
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
	answers := map[string]bool{}
	for _, r := range p.Runs {
		if r.ThreadID == p.Thread.ID && r.Status == "completed" && human[r.UserMessageID] {
			answers[finals[r.ID].MessageID] = true
		}
	}
	sort.SliceStable(p.Messages, func(i, j int) bool { return p.Messages[i].CreatedAt.Before(p.Messages[j].CreatedAt) })
	out := make([]bridge.HistoryMessage, 0, 20)
	for _, m := range p.Messages {
		if m.ID == "" || m.ThreadID != p.Thread.ID || m.Streaming || m.CreatedAt.IsZero() || m.Notification != nil {
			continue
		}
		text := strings.TrimSpace(m.Text)
		switch {
		case m.Role == "user" && human[m.ID]:
			text = stripVoice(text)
		case m.Role == "assistant" && answers[m.ID]:
		default:
			continue
		}
		if text == "" {
			continue
		}
		id := fmt.Sprintf("%x", sha256.Sum256([]byte(m.ThreadID+"\x00"+m.ID)))
		out = append(out, bridge.HistoryMessage{ID: id, Role: m.Role, Text: text, CreatedAt: m.CreatedAt.UTC().Format(time.RFC3339Nano)})
	}
	return out[max(0, len(out)-20):]
}
