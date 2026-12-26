package mobile

import (
	"context"
	"fmt"
	"testing"
)

type answerClient struct {
	fakeClient
	calls int
}

func (c *answerClient) AnswerQuestion(ctx context.Context, target, id, text string) (bool, error) {
	c.calls++
	return target == "private-planner" && id == "request" && text == "Later", nil
}
func TestQuestionEndpoint(t *testing.T) {
	a := setup(t)
	c := &answerClient{}
	a.client = c
	a.Mint()
	tok, _, _, _ := a.redeem(a.code, "phone")
	body := fmt.Sprintf(`{"requestId":"%s.request","text":"Later"}`, a.routeID("planner", "private-planner"))
	const path = "/v1/mobile/bots/planner/answer"
	for _, tc := range []struct {
		token, body string
		status      int
	}{
		{"", body, 401}, {tok, `{}`, 422}, {tok, `{"requestId":"wrong.request","text":"Later"}`, 409}, {tok, body, 204},
	} {
		if w := request(a, "POST", path, tc.body, tc.token); w.Code != tc.status {
			t.Fatal(w.Code, w.Body)
		}
	}
	a.routes["planner"] = "other"
	if w := request(a, "POST", path, body, tok); w.Code != 409 || c.calls != 1 {
		t.Fatal(w.Code, c.calls)
	}
}
