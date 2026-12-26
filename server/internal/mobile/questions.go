package mobile

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"
	"unicode/utf16"

	"github.com/andreyvit/automation/server/internal/bridge"
)

func (a *API) answerQuestion(w http.ResponseWriter, r *http.Request) {
	if a.authenticate(w, r) == "" {
		return
	}
	bot := r.PathValue("bot")
	target := a.routes[bot]
	if target == "" {
		fail(w, 404, "unknown_bot")
		return
	}
	var input bridge.Question
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxMessageBody))
	d.DisallowUnknownFields()
	if d.Decode(&input) != nil || d.Decode(new(any)) != io.EOF || strings.TrimSpace(input.Text) == "" || len(utf16.Encode([]rune(input.Text))) > 120000 || input.RequestID == "" || len(input.RequestID) > 256 {
		fail(w, 422, "invalid_request")
		return
	}
	route, id, ok := strings.Cut(input.RequestID, ".")
	if !ok || route == "" || route != a.routeID(bot, target) || id == "" {
		fail(w, 409, "question_changed")
		return
	}
	client, ok := a.client.(bridge.QuestionResponder)
	if !ok {
		fail(w, 503, "answer_unavailable")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
	defer cancel()
	accepted, err := client.AnswerQuestion(ctx, target, id, input.Text)
	if err != nil {
		fail(w, 503, "answer_unavailable")
		return
	}
	if !accepted {
		fail(w, 409, "question_changed")
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
