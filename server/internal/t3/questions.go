package t3

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/andreyvit/automation/server/internal/bridge"
)

type inputQuestion struct {
	ID, Header, Question, InitialAnswer string
	Options                             []struct{ Label, Description, Value, Preview string }
	AllowCustomAnswer, Required         *bool
	MultiSelect                         bool
	MinSelections                       int
}

func sameQuestion(a, b *bridge.Question) bool { return a == b || (a != nil && b != nil && *a == *b) }

// Match both the open card and the current runtime request. Never answer
// approvals, secrets, choices that forbid free text, or a nested agent's card.
func (p projection) questionItem(req runtimeRequest) *turnItem {
	if req.ID == "" || req.Kind != "user_input" || req.Status != "pending" || (req.ResponseCapability.Type != "live" && req.ResponseCapability.Type != "message") {
		return nil
	}
	for i := range p.TurnItems {
		item := &p.TurnItems[i]
		if item.RequestID != req.ID || item.ThreadID != p.Thread.ID || item.ParentItemID != "" || item.Type != "user_input_request" || (item.Status != "waiting" && item.Status != "running") || len(item.Questions) == 0 {
			continue
		}
		for _, q := range item.Questions {
			if q.ID == "" || strings.TrimSpace(q.Question) == "" || (q.AllowCustomAnswer != nil && !*q.AllowCustomAnswer) || q.MinSelections > 0 {
				return nil
			}
		}
		return item
	}
	return nil
}

func (p projection) supportsQuestion(id string) bool {
	for _, req := range p.RuntimeRequests {
		if req.ID == id {
			return p.questionItem(req) != nil
		}
	}
	return false
}

func (p projection) nextQuestion() (*bridge.Question, *turnItem) {
	var first *turnItem
	for _, req := range p.RuntimeRequests {
		if item := p.questionItem(req); item != nil && (first == nil || item.Ordinal < first.Ordinal) {
			first = item
		}
	}
	if first == nil {
		return nil, nil
	}
	var lines []string
	for _, q := range first.Questions {
		lines = append(lines, q.Question)
		var labels []string
		for _, option := range q.Options {
			if label := strings.TrimSpace(option.Label); label != "" {
				labels = append(labels, label)
			}
		}
		if len(labels) > 0 {
			lines = append(lines, strings.Join(labels, ", ")+".")
		}
	}
	// Bind the answer to the exact card, including its question IDs and options.
	data, _ := json.Marshal([]any{first.RequestID, first.Questions})
	return &bridge.Question{RequestID: bridge.HistoryID(p.Thread.ID, string(data)), Text: strings.Join(lines, "\n")}, first
}

func (c *Client) AnswerQuestion(ctx context.Context, thread, id, text string) (bool, error) {
	ws, err := c.connect(ctx)
	if err != nil {
		return false, err
	}
	defer ws.CloseNow()
	s, err := c.credentials(ctx, ws.environment, "")
	if err != nil {
		return false, err
	}
	var snap historyWindow
	if err := c.readHistoryPart(ctx, thread, s, "/bounded", "", &snap); err != nil {
		return false, err
	}
	if snap.Projection.Thread.ID != thread {
		return false, ErrProtocol
	}
	q, item := snap.Projection.nextQuestion()
	if q == nil || q.RequestID != id {
		return false, nil
	}
	// One spoken response covers the whole block. T3 requires a nonempty
	// entry for each required field. Do not infer separate selections.
	answers := object{item.Questions[0].ID: text}
	for _, part := range item.Questions[1:] {
		answers[part.ID] = "See the combined spoken response to the first question."
	}
	var receipt struct{ Sequence *int64 }
	err = ws.call(ctx, "orchestration.dispatchCommand", object{
		"type": "runtime-request.respond", "threadId": thread, "requestId": item.RequestID,
		"commandId": bridge.CommandKey("answer:" + id + ":" + text), "answers": answers,
		"createdBy": "user", "creationSource": "mobile",
	}, &receipt)
	if err != nil {
		return false, err
	}
	if receipt.Sequence == nil || *receipt.Sequence < 0 {
		return false, ErrProtocol
	}
	return true, nil
}
