package mobile

import (
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
)

const respondPath = "/v1/mobile/page/respond"

func (p *testPager) respond(id, state string) *httptest.ResponseRecorder {
	return request(p.API, "POST", respondPath, fmt.Sprintf(`{"pageId":%q,"state":%q}`, id, state), p.phone)
}

func checkPageResponse(t *testing.T, w *httptest.ResponseRecorder, code int, id, state string) {
	t.Helper()
	var got struct {
		PageID string `json:"pageId"`
		State  string `json:"state"`
		Error  struct{ Code, Message string }
	}
	want := map[int]string{409: "page_conflict", 404: "page_not_found", 422: "invalid_response"}[code]
	if w.Code != code || json.Unmarshal(w.Body.Bytes(), &got) != nil || got.Error.Code != want ||
		(code == 409 && got.Error.Message == "") || (id != "" && (got.PageID != id || got.State != state)) {
		t.Fatalf("want %d %s %s %s, got %d %s", code, want, id, state, w.Code, w.Body)
	}
}

func TestPageResponseValidation(t *testing.T) {
	p := newTestPager(t)
	s := p.start("a", "W", 600, 202)
	for token, code := range map[string]int{"": 401, p.push.token: 403} {
		if w := request(p.API, "POST", respondPath, `{"pageId":"`+s.PageID+`","state":"accepted"}`, token); w.Code != code {
			t.Fatal(w.Code, w.Body)
		}
	}
	for _, id := range []string{"", s.PageID[:31], s.PageID + "0", strings.Repeat("A", 32), strings.Repeat("g", 32)} {
		checkPageResponse(t, p.respond(id, "accepted"), 422, "", "")
	}
	for _, state := range []string{"", "seen", "Accepted", "declined ", "expired", "pending", "canceled"} {
		checkPageResponse(t, p.respond(s.PageID, state), 422, "", "")
	}
	checkPageResponse(t, request(p.API, "POST", respondPath, "{", p.phone), 422, "", "")
	checkPageResponse(t, p.respond(strings.Repeat("f", 32), "accepted"), 404, "", "")
	if got := p.status("a"); got != s || got.State != "pending" {
		t.Fatal(got)
	}
	p.events("")
}

func TestSeenPageExpiresWithoutEscalation(t *testing.T) {
	p := newTestPager(t)
	s := p.start("a", "E1", 1800, 202)
	p.ack(s.PageID)
	p.events("seen")
	p.restart()
	p.ack(s.PageID)
	if next := p.step(900, 1); !next.Equal(s.Until) {
		t.Fatal(next)
	}
	if got := p.status("a"); got.State != "seen" || got.Until != s.Until {
		t.Fatal(got)
	}
	p.events("seen")
	p.step(900, 1)
	p.events("seen,expired")
	checkPageResponse(t, p.respond(s.PageID, "accepted"), 409, s.PageID, "expired")
	p.ack(s.PageID)
	if got := p.status("a"); got.State != "expired" {
		t.Fatal(got)
	}
	p.events("seen,expired")
}

func TestSeenPageCancelReleasesOnlyItsOwnSlot(t *testing.T) {
	p := newTestPager(t)
	a := p.start("a", "E2", 600, 202)
	p.ack(a.PageID)
	b := p.start("b", "E1", 600, 202)
	if b.Busy || p.status("a").State != "seen" {
		t.Fatal(b)
	}
	cancel := `{"alertId":"a","pageId":"` + a.PageID + `","reason":"Resolved"}`
	if s := p.post("/cancel", cancel, 200); s.State != "canceled" {
		t.Fatal(s)
	}
	p.restart()
	checkPageResponse(t, p.respond(a.PageID, "declined"), 409, a.PageID, "canceled")
	p.ack(a.PageID)
	if p.status("b") != b || !p.start("c", "E1", 600, 202).Busy {
		t.Fatal("lost second page's escalation slot")
	}
	p.events("seen,canceled")
}

func TestPageDecisionSurvivesReplacementAndExpiry(t *testing.T) {
	for _, decision := range []string{"accepted", "declined"} {
		t.Run(decision, func(t *testing.T) {
			p := newTestPager(t)
			a := p.start("a", "E2", 300, 202)
			opposite, events := "declined", decision
			if decision == "declined" {
				opposite, events = "accepted", "seen,declined"
				p.ack(a.PageID)
				p.restart()
			}
			checkPageResponse(t, p.respond(a.PageID, decision), 200, a.PageID, decision)
			p.events(events)
			p.ack(a.PageID)
			if got := p.status("a"); got.State != decision {
				t.Fatal(got)
			}
			b := p.start("a", "E1", 1800, 202)
			p.clock = a.Until.Add(time.Second)
			p.restart()
			checkPageResponse(t, p.respond(a.PageID, decision), 200, a.PageID, decision)
			checkPageResponse(t, p.respond(a.PageID, opposite), 409, a.PageID, decision)
			p.ack(a.PageID)
			if got := p.start("a", "E2", 300, 200); got.PageID != a.PageID || got.State != decision || p.status("a") != b {
				t.Fatal(got)
			}
			p.events(events)
		})
	}
}

func TestConcurrentPageDecisions(t *testing.T) {
	p := newTestPager(t)
	s := p.start("a", "E1", 600, 202)
	start := make(chan struct{})
	type result struct {
		state string
		w     *httptest.ResponseRecorder
	}
	results := make(chan result, 2)
	for _, state := range []string{"accepted", "declined"} {
		go func() { <-start; results <- result{state, p.respond(s.PageID, state)} }()
	}
	close(start)
	first, second := <-results, <-results
	if first.w.Code == 409 {
		first, second = second, first
	}
	if got := p.status("a"); got.State != first.state {
		t.Fatal(got)
	}
	checkPageResponse(t, first.w, 200, s.PageID, first.state)
	checkPageResponse(t, second.w, 409, s.PageID, first.state)
	p.step(600, 1)
	p.events(first.state)
}

func TestLegacyPageResponses(t *testing.T) {
	p := newTestPager(t)
	until := p.clock.Add(10 * time.Minute)
	active := PageStatus{ID: "a", PageID: strings.Repeat("a", 32), Level: "E1", State: "active", Until: until}
	old := PageStatus{ID: "a", PageID: strings.Repeat("b", 32), Level: "W", State: "acknowledged", Until: until}
	seen := PageStatus{ID: "c", PageID: strings.Repeat("c", 32), Level: "E2", State: "acknowledged", Until: until}
	// Old servers kept per-level receipts but removed acknowledged jobs.
	if err := p.db.Update(func(tx *bolt.Tx) error {
		for key, receipt := range map[string]PageStatus{"a": active, "a\x00W": old, "c": seen, "c\x00E2": seen} {
			if err := pagePut(tx, pageStatuses, key, receipt); err != nil {
				return err
			}
		}
		return pagePut(tx, activePages, "a", pageJob{PageStatus: active, BotID: "planner"})
	}); err != nil {
		t.Fatal(err)
	}
	p.restart()
	checkPageResponse(t, p.respond(old.PageID, "accepted"), 409, old.PageID, "canceled")
	if got := p.start(old.ID, old.Level, 600, 200); got.PageID != old.PageID || got.State != "canceled" {
		t.Fatal("superseded receipt", got)
	}
	if got := p.status("a"); got.State != "pending" || got.PageID != active.PageID {
		t.Fatal(got)
	}
	if got := p.status("c"); got.State != "seen" {
		t.Fatal(got)
	}
	p.events("")
	checkPageResponse(t, p.respond(seen.PageID, "declined"), 200, seen.PageID, "declined")
	checkPageResponse(t, p.respond(active.PageID, "accepted"), 200, active.PageID, "accepted")
	p.events("declined,accepted")
}

func TestSeenPageKeepsSenderDeadline(t *testing.T) {
	for _, tc := range []struct {
		name              string
		seenAt, respondAt time.Duration
		code              int
		state, events     string
	}{
		{"after ring limit", 14*time.Minute + 50*time.Second, 15*time.Minute + 10*time.Second, 200, "accepted", "seen,accepted"},
		{"after sender TTL", 14*time.Minute + 50*time.Second, time.Hour + time.Second, 409, "expired", "seen,expired"},
		{"seen at ring limit", 15 * time.Minute, 15*time.Minute + 10*time.Second, 409, "expired", "expired"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newTestPager(t)
			start := p.clock
			s := p.start("a", "E2", 3600, 202)
			p.restart()
			p.clock = start.Add(tc.seenAt)
			p.ack(s.PageID)
			p.restart()
			if p.clock.Before(s.Until) {
				if next := p.step(0, 1); !next.Equal(start.Add(time.Hour)) {
					t.Fatal("wrong seen deadline", next)
				}
			}
			p.clock = start.Add(tc.respondAt)
			checkPageResponse(t, p.respond(s.PageID, "accepted"), tc.code, s.PageID, tc.state)
			p.events(tc.events)
		})
	}
}
