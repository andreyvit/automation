package bridge

import "context"

type Question struct {
	RequestID string `json:"requestId"`
	Text      string `json:"text"`
}

type QuestionResponder interface {
	// AnswerQuestion returns false without an error for a stale question.
	AnswerQuestion(ctx context.Context, thread, requestID, text string) (bool, error)
}

type questionKey struct{}

// WithQuestions keeps supported mobile streams attached while T3 awaits input.
func WithQuestions(ctx context.Context) context.Context {
	return context.WithValue(ctx, questionKey{}, true)
}
func SupportsQuestions(ctx context.Context) bool { return ctx.Value(questionKey{}) == true }
