package mobile

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
)

func TestPageRecoverInitial(t *testing.T) {
	for _, tc := range []struct {
		level string
		busy  bool
		grace time.Duration
	}{
		{"W", false, 0}, {"E1", true, 0}, {"E1", false, time.Minute}, {"E2", false, 3 * time.Minute},
	} {
		t.Run(fmt.Sprintf("%s_busy_%t", tc.level, tc.busy), func(t *testing.T) {
			p := newTestPager(t)
			j := pageJob{PageStatus: PageStatus{ID: "lost", PageID: strings.Repeat("a", 32), Level: tc.level, State: "active", Busy: tc.busy, Until: p.clock.Add(15 * time.Minute)}, BotID: "planner", Title: tc.level + ": Now", Body: "Check", InitialPending: true}
			if err := p.db.Update(func(tx *bolt.Tx) error { return j.save(tx) }); err != nil {
				t.Fatal(err)
			}
			// Nothing remains of the original request or its wakeup signal.
			next := p.step(200, 1)
			if p.pushes[0]["aps"].(map[string]any)["sound"] != "default" {
				t.Fatal("missing gentle")
			}
			if s := p.status(j.ID); s.Attempts != 1 || s.Accepted != 1 {
				t.Fatal(s)
			}
			// A handler that lost the reservation gets the scheduler's counts.
			if _, err := p.dispatchPage(context.Background(), &j, false, ""); err != nil || j.Attempts != 1 || j.Accepted != 1 {
				t.Fatal(j, err)
			}
			p.step(0, 1)
			if tc.grace == 0 {
				if !next.Equal(j.Until) {
					t.Fatal(next)
				}
				p.step(300, 1)
			} else {
				if !next.Equal(p.clock.Add(tc.grace)) {
					t.Fatal(next)
				}
				p.step(int(tc.grace.Seconds())-1, 1)
				p.step(1, 2)
			}
		})
	}
}

func TestLegacyAlertReceipts(t *testing.T) {
	p := newTestPager(t)
	prior := Summary{ID: "old", Accepted: 2, Failed: 1, Note: "apns_accepted_not_delivery_confirmed", Results: []Result{{ID: "retained"}}}
	if err := p.db.Update(func(tx *bolt.Tx) error {
		if err := pagePut(tx, []byte("mobile.alerts"), prior.ID, prior); err != nil {
			return err
		}
		return tx.Bucket([]byte("mobile.alerts")).Put([]byte("unknown"), []byte("pending"))
	}); err != nil {
		t.Fatal(err)
	}
	legacy := func(id string) *httptest.ResponseRecorder {
		return request(p.API, "POST", "/v1/mobile/alerts", fmt.Sprintf(`{"alertId":%q,"botId":"planner","interruptionLevel":"time-sensitive","title":"Now","body":"Check","ttlSeconds":600}`, id), p.push.token)
	}
	replay := func() {
		t.Helper()
		w := legacy("old")
		var got Summary
		if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &got) != nil || !got.Replay || got.Accepted != 2 || got.Failed != 1 || len(got.Results) != 1 || got.Results[0].ID != "retained" {
			t.Fatal(w.Body)
		}
		if s := p.start("old", "W", 600, 200); s.State != "legacy" || s.Accepted != 2 || s.Failed != 1 || s.PageID != "" {
			t.Fatal(s)
		}
		if w := legacy("unknown"); w.Code != 503 || !strings.Contains(w.Body.String(), "dispatch_outcome_unknown") {
			t.Fatal(w.Body)
		}
		p.start("unknown", "", 600, 503)
	}
	replay()
	if s := p.status("old"); s.State != "legacy" {
		t.Fatal(s)
	}
	p.post("/status", `{"alertId":"unknown"}`, 503)
	p.step(0, 0)
	upgraded := p.start("old", "E2", 600, 202)
	replay()
	if s := p.status("old"); s != upgraded {
		t.Fatal(s)
	}
	p.step(180, 2)
}

func TestPageReplacedDuringGentle(t *testing.T) {
	p := newTestPager(t)
	entered, release := make(chan struct{}), make(chan struct{})
	send := p.push.send
	p.push.send = func(ctx context.Context, d registration, v Alert, b []byte) Result {
		if len(p.pushes) == 0 {
			close(entered)
			<-release
		}
		return send(ctx, d, v, b)
	}
	start := func(level string) <-chan *httptest.ResponseRecorder {
		ch := make(chan *httptest.ResponseRecorder, 1)
		go func() {
			ch <- request(p.API, "POST", "/v1/mobile/page", fmt.Sprintf(`{"alertId":"race","botId":"planner","level":%q,"title":"Now","body":"Check","ttlSeconds":600}`, level), p.push.token)
		}()
		return ch
	}
	first := start("W")
	<-entered
	<-p.wakeChanged
	second := start("E1")
	<-p.wakeChanged // replacement committed while APNs still holds push.mu
	close(release)
	check := func(ch <-chan *httptest.ResponseRecorder, state string) PageStatus {
		t.Helper()
		w := <-ch
		var s PageStatus
		if w.Code != 202 || json.Unmarshal(w.Body.Bytes(), &s) != nil || s.State != state || s.Attempts != 1 || s.Accepted != 1 {
			t.Fatal(w.Code, w.Body)
		}
		return s
	}
	old := check(first, "canceled")
	current := check(second, "active")
	if p.status("race") != current || p.start("race", "W", 600, 200) != old {
		t.Fatal("wrong receipt")
	}
}

func TestPageDeepLinkEscaping(t *testing.T) {
	p := newTestPager(t)
	p.start("need + time", "W", 60, 202)
	if got := p.pushes[0]["deepLink"]; got != "automationmobile://bot/planner?alert=need%20%2B%20time" {
		t.Fatal(got)
	}
}

func TestMissingCancelGuardCannotStopUpgrade(t *testing.T) {
	p := newTestPager(t)
	old := p.start("x", "E2", 600, 202)
	fresh := p.start("x", "E1", 600, 202)
	p.post("/cancel", `{"alertId":"x","reason":"resolved"}`, 422)
	p.post("/cancel", `{"alertId":"x","reason":"resolved","pageId":"`+old.PageID+`"}`, 409)
	if p.status("x") != fresh {
		t.Fatal("replacement stopped")
	}
	p.step(60, 4)
}

func TestRecoverCommittedCancellation(t *testing.T) {
	p := newTestPager(t)
	old := p.start("x", "E2", 600, 202)
	// Stop after the replacement transaction, before either APNs call.
	replacement := pageJob{PageStatus: PageStatus{ID: "x", PageID: strings.Repeat("b", 32), Level: "E1", State: "active", Until: p.clock.Add(time.Hour)}, BotID: "planner", InitialPending: true}
	var stopped pageJob
	err := p.changePages(func(tx *bolt.Tx, jobs []pageJob, now time.Time) error {
		stopped = jobs[0]
		if err := stopped.finish(tx, "canceled", "replacement", now); err != nil {
			return err
		}
		return replacement.save(tx)
	})
	if err != nil {
		t.Fatal(err)
	}
	a, err := New(p.db, p.bundle, p.routes, p.client)
	if err != nil {
		t.Fatal(err)
	}
	a.push.send = p.push.send
	a.push.token = p.push.token
	a.now = p.now
	p.API = a
	p.step(1, 3)
	if p.pushes[1]["pageId"] != old.PageID || p.pushes[1]["canceled"] != true || p.pushes[2]["pageId"] != replacement.PageID {
		t.Fatal("wrong recovery order")
	}
	if _, err := p.dispatchPage(t.Context(), &stopped, false, "replacement"); err != nil {
		t.Fatal(err)
	}
	p.step(1, 3)
	p.events("canceled")
}

func TestLegacyWakeBlocksUpgrade(t *testing.T) {
	a := setup(t)
	for _, active := range []bool{true, false} {
		until := time.Now().Add(-time.Minute)
		if active {
			until = time.Now().Add(time.Minute)
		}
		if err := a.db.Update(func(tx *bolt.Tx) error { return pagePut(tx, []byte("wake-v1"), "\x00", map[string]any{"Until": until}) }); err != nil {
			t.Fatal(err)
		}
		_, err := New(a.db, a.bundle, a.routes, a.client)
		if (err != nil) != active {
			t.Fatal(active, err)
		}
	}
}

func TestLateInitialNoAlarmPromise(t *testing.T) {
	p := newTestPager(t)
	j := pageJob{PageStatus: PageStatus{ID: "late", PageID: strings.Repeat("a", 32), Level: "E2", State: "active", Until: p.clock.Add(5 * time.Minute)}, BotID: "planner", InitialPending: true}
	if err := p.db.Update(func(tx *bolt.Tx) error { return j.save(tx) }); err != nil {
		t.Fatal(err)
	}
	p.step(240, 1)
	if p.pushes[0]["aps"].(map[string]any)["alert"].(map[string]any)["subtitle"] != nil {
		t.Fatal("impossible alarm promised")
	}
	p.step(60, 1)
}

func TestGoneLastPagerDevice(t *testing.T) {
	p := newTestPager(t)
	p.push.send = func(context.Context, registration, Alert, []byte) Result { return Result{Status: "unregistered_token"} }
	s := p.start("x", "E1", 600, 202)
	if !s.NoCapableDevice || s.Failed != 1 || p.status("x") != s {
		t.Fatal(s)
	}
}
