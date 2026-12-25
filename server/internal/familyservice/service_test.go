package familyservice

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/familyagent"
	"github.com/andreyvit/automation/server/internal/familynight"
	"github.com/andreyvit/automation/server/internal/familytg"
	bolt "go.etcd.io/bbolt"
)

type fake struct {
	events               chan []familytg.Update
	answered, waiting    chan struct{}
	sent                 []string
	submitted            []bridge.Message
	raw                  string
	failSend, failSubmit bool
}

func (f *fake) CheckThread(context.Context, string) error { return nil }
func (f *fake) Poll(ctx context.Context, off int64) ([]familytg.Update, error) {
	select {
	case u := <-f.events:
		return u, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (f *fake) Prepare(ctx context.Context, u familytg.Update) (bridge.Message, error) {
	return bridge.Message{Text: u.Text}, nil
}

func (f *fake) Answer(context.Context, string, string) error { close(f.answered); return nil }

func (f *fake) Clear(context.Context, string, int64) error { return nil }

func (f *fake) Send(ctx context.Context, actor, text string, _ [][]familytg.Button) (int64, error) {
	f.sent = append(f.sent, actor+" "+text)
	if f.failSend {
		return 0, errors.New("ambiguous")
	}
	return 70, nil
}

func (f *fake) Submit(ctx context.Context, m bridge.Message) (string, error) {
	f.submitted = append(f.submitted, m)
	if f.failSubmit {
		return "", errors.New("receipt lost")
	}
	return "run", nil
}

func (f *fake) Wait(ctx context.Context, thread, id string, p bridge.Progress) (bridge.Result, error) {
	if id != "run" || thread != "thread" || p != nil {
		panic("wrong destination")
	}
	if f.waiting != nil {
		close(f.waiting)
		<-ctx.Done()
		return bridge.Result{}, ctx.Err()
	}
	return bridge.Result{Status: "completed", Text: f.raw}, nil
}

func config(t *testing.T) Config {
	dir := t.TempDir()
	if e := os.Chmod(dir, 0700); e != nil {
		t.Fatal(e)
	}
	c := Config{Thread: "thread", MemberName: "Example", MemberID: 1, OwnerID: 2, StateFile: dir + "/db", RulesFile: dir + "/rules", SpecFile: dir + "/spec", InitialOffset: 10}
	r := familynight.DefaultRules()
	r.Enabled = true
	b, _ := json.Marshal(r)
	if e := os.WriteFile(c.RulesFile, b, 0600); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(c.SpecFile, []byte("synthetic spec"), 0600); e != nil {
		t.Fatal(e)
	}
	return c
}

func openTest(t *testing.T, c Config, f *fake) *Service {
	s, e := Open(c, f, f)
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { s.Close() })
	if c.Thread != "" {
		s.now = func() time.Time { return time.Date(2000, 1, 1, 0, 0, 0, 0, time.UTC) }
		if e := s.enable(); e != nil {
			t.Fatal(e)
		}
		s.now = time.Now
	}
	return s
}

func head(t *testing.T, s *Service) *job {
	var j job
	if e := s.db.View(func(tx *bolt.Tx) error {
		_, v := tx.Bucket(inbox).Cursor().First()
		if v == nil {
			return nil
		}
		return json.Unmarshal(v, &j)
	}); e != nil {
		t.Fatal(e)
	}
	return &j
}

func step(t *testing.T, s *Service) {
	t.Helper()
	if retry, e := s.step(t.Context(), head(t, s)); retry || e != nil {
		t.Fatalf("retry %v err %v", retry, e)
	}
}

func TestReplayAndBindings(t *testing.T) {
	f := &fake{raw: `{"actions":[{"text":"ok","buttons":[[{"text":"tap","callback_data":"more"}]]}]}`}
	c := config(t)
	now := time.Now().UTC()
	c.QuarantineBefore = now.Add(-time.Hour)
	s := openTest(t, c, f)
	batch := []familytg.Update{{ID: 9, Actor: "member"}, {ID: 10, Actor: "owner", Text: "private diary"}, {ID: 11, Actor: "member", At: now.Add(-2 * time.Hour)}, {ID: 12, Actor: "member", At: now, Text: "hello"}, {ID: 13}}
	for range 2 {
		if off, _, e := s.accept(batch, now); e != nil || off != 14 {
			t.Fatal(off, e)
		}
	}
	r, e := s.Review(0, "")
	if e != nil || len(r.Quarantined) != 1 || r.DiscardedOwner != 1 {
		t.Fatal(e, r)
	}
	step(t, s)
	f.failSubmit = true
	if retry, e := s.step(t.Context(), head(t, s)); !retry || e != nil {
		t.Fatal(retry, e)
	}
	s.Close()
	s = openTest(t, c, f)
	f.failSubmit = false
	step(t, s)
	if head(t, s).RunID != "run" || len(f.submitted) != 2 || f.submitted[0].ID == "" || f.submitted[0].ID != f.submitted[1].ID || f.submitted[0].Text != f.submitted[1].Text || strings.Contains(f.submitted[0].Text, "private diary") {
		t.Fatal("bad replay")
	}
	s.Close()
	s = openTest(t, c, f)
	for range 3 {
		step(t, s)
	}
	if len(f.submitted) != 2 || len(f.sent) != 1 || f.sent[0] != "member ok" || head(t, s).Update.Actor != "" {
		t.Fatal(f.sent)
	}
	for i, id := range []int64{71, 70, 70} {
		_, a, e := s.accept([]familytg.Update{{ID: int64(14 + i), Actor: "member", At: now, CallbackID: "q", Data: "more", MessageID: id}}, now)
		if e != nil || len(a) != 1 || a[0].clear != (i == 1) {
			t.Fatal(i, e, a)
		}
	}
}

func TestAmbiguousAndMalformed(t *testing.T) {
	f := &fake{raw: "raw secret", failSend: true}
	c := config(t)
	s := openTest(t, c, f)
	_, _, e := s.accept([]familytg.Update{{ID: 11, Actor: "member", Text: "hi", At: time.Now()}}, time.Now())
	if e != nil {
		t.Fatal(e)
	}
	for range 4 {
		step(t, s)
	}
	s.Close()
	s = openTest(t, c, f)
	step(t, s)
	if len(f.sent) != 1 || f.sent[0] != "member "+failure || head(t, s).Update.Actor != "" {
		t.Fatal(f.sent)
	}
}

var evening = time.Date(2026, 12, 25, 19, 15, 0, 0, time.UTC)

func TestArrival(t *testing.T) {
	st := state{}
	st.Active.Rules = familynight.DefaultRules()
	st.Active.Rules.Enabled = true
	j := job{Update: familytg.Update{At: evening}}
	r := familyagent.Result{Arrived: true}
	if apply(&st, &j, r, evening.Add(24*time.Hour)) || !st.Active.State.ArrivedAt.IsZero() {
		t.Fatal("accepted stale")
	}
	if !apply(&st, &j, r, evening.Add(time.Hour)) || !st.Active.State.ArrivedAt.Equal(evening) {
		t.Fatal(st)
	}
}

func TestTapWhileWaiting(t *testing.T) {
	f := &fake{events: make(chan []familytg.Update, 2), waiting: make(chan struct{}), answered: make(chan struct{})}
	c := config(t)
	c.InitialNight = familynight.State{Night: "2026-12-25", ButtonSent: true}
	s := openTest(t, c, f)
	s.now = func() time.Time { return evening }
	showing, stopped := make(chan struct{}), make(chan struct{})
	s.show = func(ctx context.Context, _ string) (bool, error) {
		close(showing)
		<-ctx.Done()
		close(stopped)
		return false, ctx.Err()
	}
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	done := make(chan error, 1)
	go func() { done <- s.Run(ctx) }()
	defer func() {
		cancel()
		if e := <-done; e != nil {
			t.Error(e)
		}
	}()
	f.events <- []familytg.Update{{ID: 12, Actor: "member", At: evening, Text: "hi"}}
	wait := func(ch chan struct{}) {
		t.Helper()
		select {
		case <-ch:
		case <-ctx.Done():
			t.Fatal("timeout")
		}
	}
	wait(f.waiting)
	wait(showing)
	f.events <- []familytg.Update{{ID: 13, Actor: "member", At: evening, CallbackID: "tap", Data: "bedtime:2026-12-25"}}
	wait(f.answered)
	wait(stopped)
	r, e := s.Review(0, "")
	if e != nil || !r.Active.State.ArrivedAt.Equal(evening) {
		t.Fatal(e, r)
	}
}

func TestDisabledAndApproval(t *testing.T) {
	c := config(t)
	c.Thread = ""
	f := &fake{}
	s := openTest(t, c, f)
	now := s.started.Add(time.Second)
	_, a, e := s.accept([]familytg.Update{{ID: 10, Actor: "member", At: now.Add(-time.Minute), Text: "older"}, {ID: 11, Actor: "member", At: now, Text: "a"}, {ID: 12, Actor: "member", At: now, Text: "b"}}, now)
	if e != nil || len(a) != 1 || a[0].u.ID != 11 || head(t, s).Update.Actor != "" {
		t.Fatal(a, e)
	}
	if e := s.change(func(st *state, _ *bolt.Tx) error {
		p := familyagent.Proposal{Spec: "new", Revision: 1, Rules: st.Active.Rules}
		p.Rules.Enabled = false
		j := job{Input: st.Active}
		j.Input.Now = now
		r := familyagent.Result{Proposal: &p}
		if !apply(st, &j, r, now) || apply(st, &j, r, now) {
			t.Fatal("pending was overwritten")
		}
		return nil
	}); e != nil {
		t.Fatal(e)
	}
	r, e := s.Review(0, "")
	if e != nil || r.Digest == "" || !r.Active.Rules.Enabled {
		t.Fatal(r, e)
	}
	if _, e = s.Review(2, r.Digest); e == nil {
		t.Fatal("wrong base")
	}
	if _, e = s.Review(1, "wrong"); e == nil {
		t.Fatal("wrong digest")
	}
	r, e = s.Review(1, r.Digest)
	if e != nil || r.Pending != nil || r.Active.Revision != 2 || r.Active.Rules.Enabled || len(r.History) != 1 {
		t.Fatal(r, e)
	}
	select {
	case <-s.schedule:
	default:
		t.Fatal("scheduler did not wake")
	}
	s.Close()
	c.Thread = "thread"
	s = openTest(t, c, f)
	r, e = s.Review(0, "")
	if e != nil || len(r.Quarantined) != 3 || r.Active.Spec != "new" || r.Active.Revision != 2 || head(t, s).Update.Actor != "" {
		t.Fatal(r, e)
	}
}

type conflict struct{ *fake }

func (conflict) Poll(context.Context, int64) ([]familytg.Update, error) {
	return nil, familytg.ErrConflict
}

func TestPollConflictAndPermissions(t *testing.T) {
	c := config(t)
	c.Thread = ""
	s := openTest(t, c, &fake{})
	s.tg = conflict{&fake{}}
	if err := s.Run(t.Context()); !errors.Is(err, familytg.ErrConflict) {
		t.Fatal(err)
	}
	s.Close()
	if e := os.Chmod(c.StateFile, 0644); e != nil {
		t.Fatal(e)
	}
	if _, e := Open(c, nil, nil); e == nil {
		t.Fatal("accepted public state")
	}
	if e := os.Chmod(c.SpecFile, 0644); e != nil {
		t.Fatal(e)
	}
	if _, e := Private(c.SpecFile); e == nil {
		t.Fatal("accepted public settings")
	}
}

func TestExpiredBindings(t *testing.T) {
	c := familyagent.Context{Rules: familynight.DefaultRules(), Revision: 2}
	b := binding{evening.Add(24 * time.Hour), "2026-12-25", 2}
	if !b.valid(c, evening) || b.valid(c, evening.Add(6*time.Hour)) {
		t.Fatal("night boundary")
	}
	b.Expires = evening
	if b.valid(c, evening) {
		t.Fatal("expiry")
	}
}

type offline struct {
	*fake
	checked chan string
}

func (o offline) CheckThread(ctx context.Context, thread string) error {
	o.checked <- thread
	return errors.New("unavailable")
}

func TestOfflineRemindersAndRetention(t *testing.T) {
	c := config(t)
	c.InitialNight = familynight.State{Night: "2026-12-25", ButtonSent: true}
	f := &fake{events: make(chan []familytg.Update, 1)}
	o := offline{f, make(chan string, 1)}
	s, err := Open(c, f, o)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	s.now = func() time.Time { return evening }
	showing := make(chan struct{})
	s.show = func(ctx context.Context, _ string) (bool, error) {
		close(showing)
		<-ctx.Done()
		return false, ctx.Err()
	}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- s.Run(ctx) }()
	f.events <- []familytg.Update{{ID: 10, Actor: "member", At: evening.Add(-time.Hour), Text: "before enable"}}
	select {
	case thread := <-o.checked:
		if thread != c.Thread {
			t.Error(thread)
		}
	case <-ctx.Done():
		t.Error("no check")
	}
	select {
	case <-showing:
	case <-ctx.Done():
		t.Error("no reminder")
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	r, err := s.Review(0, "")
	if err != nil || r.ChatEnabled || r.Queued != 0 || len(r.Quarantined) != 1 || len(f.submitted) > 0 {
		t.Fatal(r, err)
	}
	if err := s.enable(); err != nil {
		t.Fatal(err)
	}
	_, _, err = s.accept([]familytg.Update{{ID: 11, Actor: "member", At: evening.Add(-time.Second), Text: "late backlog"}, {ID: 12, Actor: "member", At: evening.Add(time.Second), Text: "fresh"}}, evening.Add(time.Second))
	if err != nil || head(t, s).Update.ID != 12 {
		t.Fatal(err)
	}
	r, err = s.Review(0, "")
	if err != nil || len(r.Quarantined) != 2 || r.Queued != 1 {
		t.Fatal(r, err)
	}
	s.now = func() time.Time { return evening.Add(retention + time.Second) }
	if err := s.db.Update(func(tx *bolt.Tx) error { _, err := expire(tx, s.now(), false); return err }); err != nil {
		t.Fatal(err)
	}
	r, err = s.Review(0, "")
	if err != nil || len(r.Quarantined) != 0 || r.Queued != 0 {
		t.Fatal(r, err)
	}
}

func TestHelperDeadline(t *testing.T) {
	r := familynight.DefaultRules()
	cutoff := time.Date(2026, 12, 26, 0, 0, 0, 0, time.UTC)
	if d := helperDeadline(r, "2026-12-25", cutoff.Add(-time.Second)); !d.Equal(cutoff) {
		t.Fatal(d)
	}
	if d := helperDeadline(r, "2026-12-25", evening); !d.Equal(evening.Add(80 * time.Second)) {
		t.Fatal(d)
	}
}

func TestRejectedReplyDelayAndLimit(t *testing.T) {
	c := config(t)
	f := &fake{}
	s := openTest(t, c, f)
	now := time.Now().UTC()
	s.now = func() time.Time { return now }
	if _, _, err := s.accept([]familytg.Update{{ID: 10, Actor: "member", At: now, Text: "first"}, {ID: 11, Actor: "member", At: now, Text: "second"}}, now); err != nil {
		t.Fatal(err)
	}
	j := head(t, s)
	j.Ready = true
	j.Actions = []familyagent.Action{{Text: "first"}, {Text: "next"}}
	for i := 0; i < 3; i++ {
		// Recreate the write-ahead state at the moment Telegram rejects the send.
		advanced := *j
		advanced.Actions = j.Actions[1:]
		advanced.SendRetries = 0
		advanced.RetryAt = time.Time{}
		if err := s.save(&advanced); err != nil {
			t.Fatal(err)
		}
		if err := s.deferRejected(j); err != nil {
			t.Fatal(err)
		}
		if i == 0 {
			s.Close()
			s = openTest(t, c, f)
			s.now = func() time.Time { return now }
			ready, next, err := s.nextJob(now)
			if err != nil || ready.Update.ID != 11 || !next.Equal(now.Add(time.Minute)) {
				t.Fatal(ready, next, err)
			}
			ready.Ready = true
			if _, err := s.deliver(t.Context(), &ready); err != nil {
				t.Fatal(err)
			}
		}
		if i < 2 {
			ready, next, err := s.nextJob(now.Add(59 * time.Second))
			if err != nil || ready.Update.ID != 0 || !next.Equal(now.Add(time.Minute)) {
				t.Fatal(ready, next, err)
			}
			now = next
			ready, _, err = s.nextJob(now)
			if err != nil || ready.Update.ID != 10 || ready.SendRetries != i+1 || ready.Actions[0].Text != "first" {
				t.Fatal(ready, err)
			}
			j = &ready
		}
	}
	step(t, s)
	if len(f.sent) != 1 || f.sent[0] != "member next" {
		t.Fatal(f.sent)
	}
}
