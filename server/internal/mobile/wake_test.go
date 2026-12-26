package mobile

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
)

type testPager struct {
	*API
	t      *testing.T
	phone  string
	clock  time.Time
	pushes []map[string]any
}

func newTestPager(t *testing.T) *testPager {
	a := setup(t)
	const id = "00000000-0000-0000-0000-000000000001"
	a.Mint()
	phone, _, _, _ := a.redeem(a.code, id)
	p := &testPager{API: a, t: t, phone: phone, clock: time.Now().UTC()}
	a.now = func() time.Time { return p.clock }
	a.push.token = strings.Repeat("b", 64)
	if request(a, "PUT", "/v1/mobile/devices/"+id, strings.Replace(fixture(t, "device-registration"), "1.0.0", "0.1.0 (8)", 1), phone).Code != 200 {
		t.Fatal("registration")
	}
	a.push.send = func(_ context.Context, _ registration, v Alert, b []byte) Result {
		obj := decode(t, string(b))
		if v.AlertID != obj["pageId"] || !pageIDPattern.MatchString(v.AlertID) || obj["botId"] != "planner" || obj["environmentId"] != nil || obj["threadId"] != nil || len(b) > 4096 {
			t.Fatal(obj)
		}
		p.pushes = append(p.pushes, obj)
		return Result{Status: "accepted_by_apns"}
	}
	return p
}

func (p *testPager) post(path, body string, code int) PageStatus {
	p.t.Helper()
	w := request(p.API, "POST", "/v1/mobile/page"+path, body, p.push.token)
	if w.Code != code {
		p.t.Fatalf("want %d got %d: %s", code, w.Code, w.Body)
	}
	var s PageStatus
	if code < 300 && json.Unmarshal(w.Body.Bytes(), &s) != nil {
		p.t.Fatal(w.Body)
	}
	return s
}

func (p *testPager) start(id, level string, ttl, code int) PageStatus {
	p.t.Helper()
	return p.post("", fmt.Sprintf(`{"alertId":%q,"level":%q,"botId":"planner","title":"Now","body":"Check","ttlSeconds":%d}`, id, level, ttl), code)
}

func (p *testPager) status(id string) PageStatus {
	return p.post("/status", `{"alertId":"`+id+`"}`, 200)
}

func (p *testPager) ack(id string) {
	if w := request(p.API, "POST", "/v1/mobile/wake/ack", `{"wakeId":"`+id+`"}`, p.phone); w.Code != 204 {
		p.t.Fatal(w.Code)
	}
}

func (p *testPager) step(seconds int, want int) time.Time {
	p.t.Helper()
	p.clock = p.clock.Add(time.Duration(seconds) * time.Second)
	next, err := p.wakeStep(context.Background())
	if err != nil || len(p.pushes) != want {
		p.t.Fatalf("want %d pushes got %d, err=%v", want, len(p.pushes), err)
	}
	return next
}

func (p *testPager) events(want string) {
	p.t.Helper()
	var got []string
	err := p.db.View(func(tx *bolt.Tx) error {
		b := tx.Bucket(pageEventOutbox)
		if b == nil {
			return nil
		}
		return b.ForEach(func(_, v []byte) error { got = append(got, decode(p.t, string(v))["event"].(string)); return nil })
	})
	if err != nil || strings.Join(got, ",") != want {
		p.t.Fatal(got, err)
	}
}

func TestPageTiming(t *testing.T) {
	p := newTestPager(t)
	s := p.start("a", "E1", 86400, 202)
	if s.Until.Sub(p.clock) != time.Hour || s.Accepted != 1 || s.Attempts != 1 {
		t.Fatal(s)
	}
	aps := p.pushes[0]["aps"].(map[string]any)
	alert := aps["alert"].(map[string]any)
	if alert["title"] != "E1: Now" || alert["subtitle"] != "Alarm rings soon unless you open this" || aps["sound"] != "default" {
		t.Fatal(aps)
	}
	p.step(59, 1)
	p.step(1, 2)
	obj := p.pushes[1]
	aps = obj["aps"].(map[string]any)
	if obj["wakeId"] != s.PageID || obj["wakeUntil"] != float64(p.clock.Unix()+90) || aps["sound"] != nil || aps["mutable-content"] != float64(1) || aps["content-available"] != float64(1) || aps["category"] != "WAKE_UP" {
		t.Fatal(obj)
	}
	p.step(44, 2)
	p.step(1, 3)
	p.step(795, 4)
	p.events("e1_15m_unanswered")
	p.step(299, 4)
	p.step(1, 5)
	p.step(2390, 6)
	if p.pushes[5]["wakeUntil"] != float64(s.Until.Unix()) {
		t.Fatal("late alarm")
	}
	if !p.step(10, 6).IsZero() || p.status("a").State != "expired" {
		t.Fatal("expiry")
	}
	p.events("e1_15m_unanswered,expired")
}

func TestPageReplacementAndBusy(t *testing.T) {
	p := newTestPager(t)
	a := p.start("a", "E2", 3600, 202)
	if a.Until.Sub(p.clock) != 15*time.Minute || p.start("a", "E2", 600, 200) != a {
		t.Fatal(a)
	}
	b := p.start("b", "E2", 600, 202)
	if !b.Busy || p.pushes[1]["aps"].(map[string]any)["alert"].(map[string]any)["subtitle"] != nil {
		t.Fatal(b)
	}
	p.step(179, 2)
	p.step(1, 3)
	c := p.start("c", "E1", 600, 202)
	if c.Busy || p.status("a").State != "canceled" || p.pushes[3]["canceled"] != true {
		t.Fatal(c)
	}
	p.ack(a.PageID)
	p.ack(b.PageID)
	if p.status("b").State != "acknowledged" || p.status("c").State != "active" {
		t.Fatal("wrong ack")
	}
	p.step(60, 6)
	p.post("/cancel", `{"alertId":"c","reason":"Alex took over","pageId":"`+a.PageID+`"}`, 409)
	cancel := `{"alertId":"c","reason":"Alex took over","pageId":"` + c.PageID + `"}`
	if p.post("/cancel", cancel, 200).State != "canceled" {
		t.Fatal("cancel")
	}
	p.post("/cancel", cancel, 200)
	aps := p.pushes[6]["aps"].(map[string]any)
	if aps["sound"] != nil || aps["alert"].(map[string]any)["body"] != "Alex took over" || aps["mutable-content"] != float64(1) || aps["content-available"] != float64(1) {
		t.Fatal(aps)
	}
	p.step(60, 7)
	c2 := p.start("c", "E2", 300, 202)
	p.ack(c.PageID)
	if c2.PageID == c.PageID || p.status("c") != c2 {
		t.Fatal(c2)
	}
	p.step(180, 9)
	p.step(120, 9)
	p.events("canceled,acknowledged,canceled,expired")
}

func TestPageDefaultAndValidation(t *testing.T) {
	p := newTestPager(t)
	for _, level := range []string{"E1", "E2", "W2"} {
		p.start("a", level, 299, 422)
	}
	p.post("", `{"alertId":"a","botId":"unknown","title":"x","body":"x","ttlSeconds":60}`, 422)
	p.post("/cancel", `{"alertId":"a"}`, 422)
	p.post("/status", `{"alertId":"missing"}`, 404)
	for _, path := range []string{"", "/status", "/cancel"} {
		if request(p.API, "POST", "/v1/mobile/page"+path, "{}", p.phone).Code != 403 {
			t.Fatal("sender auth")
		}
	}
	a := p.start("a", "", 600, 202)
	if a.Level != "W" {
		t.Fatal(a)
	}
	p.step(301, 1)
	b := p.start("a", "E2", 300, 202)
	p.ack(a.PageID)
	if b.PageID == a.PageID || p.status("a") != b {
		t.Fatal(b)
	}
	p.ack(b.PageID)
	p.ack(b.PageID)
	p.step(300, 3)
	p.events("canceled,acknowledged")
}

func TestAckDuringRetry(t *testing.T) {
	p := newTestPager(t)
	a := p.start("a", "E1", 600, 202)
	started, release := make(chan struct{}), make(chan struct{})
	p.push.send = func(context.Context, registration, Alert, []byte) Result {
		close(started)
		<-release
		return Result{Status: "accepted_by_apns"}
	}
	p.clock = p.clock.Add(time.Minute)
	done := make(chan error, 1)
	go func() { _, err := p.wakeStep(context.Background()); done <- err }()
	<-started
	p.ack(a.PageID)
	close(release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if s := p.status("a"); s.State != "acknowledged" || s.Accepted != 2 {
		t.Fatal(s)
	}
	p.step(300, 1)
}

func TestPageCadenceAndRestart(t *testing.T) {
	p := newTestPager(t)
	p.start("a", "E1", 3600, 202)
	p.step(60, 2)
	for i := 1; i <= 18; i++ {
		p.step(45, i+2)
	}
	// The last fast retry was at 14:30. The 15-minute event has its
	// own deadline, independent of the next push.
	if next := p.step(29, 20); next.Sub(p.clock) != time.Second {
		t.Fatal(next)
	}
	p.events("")
	if next := p.step(1, 20); next.Sub(p.clock) != 270*time.Second {
		t.Fatal(next)
	}
	p.events("e1_15m_unanswered")
	// Rebuild the API on the same store, with no in-memory scheduler state.
	a, err := New(p.db, p.bundle, p.routes, nil)
	if err != nil {
		t.Fatal(err)
	}
	a.now = p.now
	a.push.send = p.push.send
	a.push.token = p.push.token
	p.API = a
	p.step(269, 20)
	p.step(1, 21)
	p.step(2430, 21)
	p.events("e1_15m_unanswered,expired")
}

func TestPageOversizeRollsBackPreemption(t *testing.T) {
	p := newTestPager(t)
	old := p.start("a", "E2", 600, 202)
	p.post("", `{"alertId":"b","botId":"planner","level":"E1","title":"Help","body":"`+strings.Repeat("x", 4096)+`","ttlSeconds":600}`, 422)
	if p.status("a") != old {
		t.Fatal("invalid page preempted E2")
	}
	p.events("")
	p.post("/cancel", `{"alertId":"a","pageId":"`+old.PageID+`","reason":"`+strings.Repeat("x", 5000)+`"}`, 200)
	p.events("canceled")
	p.step(300, 2)
}

func TestActivePageDowngradeAndLateRetry(t *testing.T) {
	p := newTestPager(t)
	first := p.start("a", "E1", 600, 202)
	p.start("a", "", 600, 409)
	p.start("a", "E2", 600, 409)
	legacy := `{"alertId":"a","botId":"planner","title":"Now","body":"Check","ttlSeconds":60,"interruptionLevel":"time-sensitive"}`
	if w := request(p.API, "POST", "/v1/mobile/alerts", legacy, p.push.token); w.Code != 409 || !strings.Contains(w.Body.String(), "active_page_cancel_first") {
		t.Fatal(w.Body)
	}
	if p.status("a") != first {
		t.Fatal("active E1 downgraded")
	}
	p.post("/cancel", `{"alertId":"a","pageId":"`+first.PageID+`","reason":"Reassessed"}`, 200)
	second := p.start("a", "E2", 600, 202)
	replay := p.start("a", "E1", 600, 200)
	if replay.PageID != first.PageID || replay.State != "canceled" || p.status("a") != second {
		t.Fatal(replay, second)
	}
	p.step(180, 4)
	p.events("canceled")
}
func TestBusyE1Milestone(t *testing.T) {
	p := newTestPager(t)
	a := p.start("a", "E1", 3600, 202)
	b := p.start("b", "E1", 3600, 202)
	if !b.Busy {
		t.Fatal(b)
	}
	p.ack(a.PageID)
	p.step(899, 2)
	p.events("acknowledged")
	p.step(1, 2)
	p.events("acknowledged,e1_15m_unanswered")
	p.step(300, 2)
}
func TestPageDeviceBuild(t *testing.T) {
	for version, want := range map[string]bool{"0.1.0": false, "0.1.0 (7)": false, "0.1.0 (8)": true, "2.0 (100)": true, "0.1.0 (8)garbage": false} {
		if supportsPager(version) != want {
			t.Fatal(version)
		}
	}
	p := newTestPager(t)
	if err := p.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(registrations)
		key, raw := b.Cursor().First()
		var reg registration
		if err := json.Unmarshal(raw, &reg); err != nil {
			return err
		}
		reg.AppVersion = "0.1.0 (7)"
		return pagePut(tx, registrations, string(key), reg)
	}); err != nil {
		t.Fatal(err)
	}
	s := p.start("a", "E1", 600, 202)
	if !s.NoCapableDevice || p.pushes[0]["aps"].(map[string]any)["alert"].(map[string]any)["subtitle"] != nil {
		t.Fatal(s)
	}
	p.step(60, 1)
	p.post("/cancel", `{"alertId":"a","pageId":"`+s.PageID+`","reason":"Handled"}`, 200)
	p.step(45, 1)
}
