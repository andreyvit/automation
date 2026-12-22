package bot

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/telegram"
	bolt "go.etcd.io/bbolt"
)

type fake struct {
	in   chan []telegram.Update
	out  chan string
	sent chan bridge.Message
	gate chan struct{}
}

func (f *fake) Poll(ctx context.Context, n int64) ([]telegram.Update, error) {
	select {
	case u := <-f.in:
		return u, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
func (f *fake) Prepare(ctx context.Context, u []telegram.Update) (bridge.Message, error) {
	if u[0].VoiceID != "" {
		select {
		case <-ctx.Done():
			return bridge.Message{}, ctx.Err()
		case <-f.gate:
		}
	}
	return bridge.Message{Text: u[0].Text}, nil
}
func (f *fake) Send(ctx context.Context, chat int64, text string) (int64, error) {
	f.out <- text
	return 42, nil
}
func (f *fake) Submit(ctx context.Context, m bridge.Message) (string, error) {
	f.sent <- m
	return m.ID, nil
}
func (f *fake) Wait(ctx context.Context, thread, id string, progress bridge.Progress) (bridge.Result, error) {
	return bridge.Result{Status: "completed", Text: "answer " + id}, nil
}
func fixture(t *testing.T) (*Service, *fake) {
	db, err := bolt.Open(filepath.Join(t.TempDir(), "state"), 0600, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	f := &fake{make(chan []telegram.Update, 10), make(chan string, 10), make(chan bridge.Message, 10), make(chan struct{})}
	s, err := New(Config{Owner: 7, Routes: map[string]string{"chief": "a", "therapy": "b"}}, db, f, f)
	if err != nil {
		t.Fatal(err)
	}
	return s, f
}
func update(id int64, text string) telegram.Update {
	return telegram.Update{ID: id, Text: text, Sender: 7, Chat: 7, Private: true}
}
func read(t *testing.T, s *Service, id int64) job {
	t.Helper()
	var j job
	if err := s.db.View(func(tx *bolt.Tx) error { return json.Unmarshal(tx.Bucket(jobs).Get(key(id)), &j) }); err != nil {
		t.Fatal(err)
	}
	return j
}
func receive[T any](t *testing.T, c chan T) T {
	t.Helper()
	select {
	case v := <-c:
		return v
	case <-time.After(3 * time.Second):
		t.Fatal("timeout")
		panic("timeout")
	}
}

func TestSwitchAndQuotedReply(t *testing.T) {
	s, _ := fixture(t)
	if err := s.Notify(t.Context(), "chief", "old"); err != nil {
		t.Fatal(err)
	}
	reply := update(2, "followup")
	reply.ReplyTo = 42
	conflict := update(4, "/therapy conflict")
	conflict.ReplyTo = 42
	stranger := update(5, "/chief")
	stranger.Sender = 8
	channel := update(6, "/chief")
	channel.Private = false
	unknown := update(7, "/typo private")
	batch := []telegram.Update{update(1, "/therapy hello"), reply, update(3, "next"), conflict, stranger, channel, unknown, update(8, "last")}
	for range 2 {
		if n, err := s.intake(s.db, batch, time.Now()); err != nil || n != 9 {
			t.Fatal(n, err)
		}
	}
	if s.Status()["pending"] != 6 {
		t.Fatal(s.Status())
	}
	if j := read(t, s, 1); j.Route != "therapy" || j.Updates[0].Text != "hello" {
		t.Fatal(j)
	}
	if read(t, s, 2).Route != "chief" || read(t, s, 3).Route != "therapy" || read(t, s, 8).Route != "therapy" {
		t.Fatal("wrong route")
	}
	for _, i := range []int64{4, 7} {
		if j := read(t, s, i); j.Notice == "" || len(j.Updates) > 0 {
			t.Fatal(j)
		}
	}
	c := s.Config
	c.Live = true
	if err := c.init(s.db); err == nil {
		t.Fatal("test state reused in live mode")
	}
}
func TestAlbumAcrossSwitch(t *testing.T) {
	s, _ := fixture(t)
	a := update(1, "")
	a.PhotoID = "pic"
	a.Album = "group"
	b := a
	b.ID = 3
	now := time.Now()
	if _, err := s.intake(s.db, []telegram.Update{a, update(2, "/therapy"), b}, now); err != nil {
		t.Fatal(err)
	}
	if j := read(t, s, 1); j.Route != "chief" || len(j.Updates) != 2 {
		t.Fatal(j)
	}
	b.ID = 4
	if _, err := s.intake(s.db, []telegram.Update{b}, now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if read(t, s, 4).Notice == "" {
		t.Fatal("late item leaked")
	}
}
func TestIndependentRoutesAndRecovery(t *testing.T) {
	s, f := fixture(t)
	voice := update(1, "first")
	voice.VoiceID = "voice"
	if _, err := s.intake(s.db, []telegram.Update{voice, update(2, "second"), update(3, "/therapy third")}, time.Now()); err != nil {
		t.Fatal(err)
	}
	// Boot with accepted but unprocessed updates already on disk.
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() { done <- s.Run(ctx) }()
	defer func() {
		cancel()
		if err := receive(t, done); !errors.Is(err, context.Canceled) {
			t.Error(err)
		}
	}()
	if m := receive(t, f.sent); m.Text != "third" || m.Thread != "b" {
		t.Fatal(m)
	}
	if answer := receive(t, f.out); answer != "[TEST therapy] answer tg-7-3" {
		t.Fatal(answer)
	}
	close(f.gate)
	for _, want := range []string{"first", "second"} {
		if m := receive(t, f.sent); m.Text != want || m.Thread != "a" {
			t.Fatal(m)
		}
	}
}
func TestExpiredAndAmbiguous(t *testing.T) {
	s, f := fixture(t)
	j := job{Ready: &bridge.Message{Text: "sensitive"}, Route: "therapy", Deadline: time.Now().Add(-time.Second)}
	if err := s.process(t.Context(), 7, j); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(receive(t, f.out), "unconfirmed") || len(f.sent) != 0 {
		t.Fatal("replayed expired message")
	}
	if err := s.process(t.Context(), 8, job{Sending: true}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(receive(t, f.out), "may be missing") || len(f.out) != 0 || s.Status()["pending"] != 0 {
		t.Fatal("duplicate send")
	}
}

func TestRebindDrainedOnly(t *testing.T) {
	s, _ := fixture(t)
	if err := s.Notify(t.Context(), "chief", "test"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.intake(s.db, []telegram.Update{update(11, "/therapy")}, time.Now()); err != nil {
		t.Fatal(err)
	}
	c := s.Config
	c.Live = true
	if c.Rebind(s.db) == nil {
		t.Fatal("rebound with pending job")
	}
	if err := s.remove(11); err != nil {
		t.Fatal(err)
	}
	if err := c.Rebind(s.db); err != nil {
		t.Fatal(err)
	}
	old := update(12, "reply")
	old.ReplyTo = 42
	if _, err := c.intake(s.db, []telegram.Update{update(11, "/therapy"), old, update(13, "hello")}, time.Now()); err != nil {
		t.Fatal(err)
	}
	if read(t, s, 12).Notice == "" || read(t, s, 13).Route != "chief" || s.Status()["pending"] != 2 {
		t.Fatal("stale state leaked")
	}
}

func TestAmbiguousAlbumNeverPartiallyDelivered(t *testing.T) {
	for _, captions := range [][]string{{"", "/therapy private"}, {"/typo", ""}} {
		s, _ := fixture(t)
		var batch []telegram.Update
		for i, caption := range captions {
			u := update(int64(i+1), caption)
			u.PhotoID = "private-photo"
			u.Album = "group"
			batch = append(batch, u)
		}
		if _, err := s.intake(s.db, batch, time.Now()); err != nil {
			t.Fatal(err)
		}
		if err := s.db.View(func(tx *bolt.Tx) error {
			return tx.Bucket(jobs).ForEach(func(_, v []byte) error {
				var j job
				if json.Unmarshal(v, &j) != nil || j.Notice == "" || len(j.Updates) > 0 {
					return errors.New("partial album queued")
				}
				return nil
			})
		}); err != nil {
			t.Fatal(err)
		}
	}
}

func TestAlbumClaimRechecksDelayedIntake(t *testing.T) {
	s, f := fixture(t)
	u := update(1, "")
	u.PhotoID = "image"
	u.Album = "group"
	now := time.Now().Add(-2 * time.Second)
	if _, err := s.intake(s.db, []telegram.Update{u}, now); err != nil {
		t.Fatal(err)
	}
	stale := read(t, s, 1)
	u.ID = 2
	u.Text = "/therapy"
	if _, err := s.intake(s.db, []telegram.Update{u}, now.Add(time.Millisecond)); err != nil {
		t.Fatal(err)
	}
	if err := s.process(t.Context(), 1, stale); err != nil {
		t.Fatal(err)
	}
	if len(f.sent) != 0 || read(t, s, 1).Notice == "" {
		t.Fatal("sent stale group")
	}
}

func TestAlbumReplyIDs(t *testing.T) {
	for _, reply := range []int64{0, 42, 43} {
		s, _ := fixture(t)
		if err := s.Notify(t.Context(), "therapy", "earlier"); err != nil {
			t.Fatal(err)
		}
		a := update(1, "")
		a.ReplyTo = 42
		a.PhotoID = "first"
		a.Album = "album"
		b := a
		b.ID = 2
		b.PhotoID = "second"
		b.ReplyTo = reply
		if _, err := s.intake(s.db, []telegram.Update{a, b}, time.Time{}); err != nil {
			t.Fatal(err)
		}
		j := read(t, s, 1)
		if reply == 43 {
			if j.Notice == "" || len(j.Updates) != 0 {
				t.Fatal("mismatched quotes accepted")
			}
		} else if j.Route != "therapy" || len(j.Updates) != 2 {
			t.Fatal("matching quote rejected")
		}
	}
}
func TestReconnectOutageBudget(t *testing.T) {
	var r reconnect
	now := time.Now()
	if r.next(now, now) != time.Second || r.next(now, now.Add(45*time.Second)) <= 0 || r.next(now.Add(89*time.Second), now.Add(91*time.Second)) > 0 {
		t.Fatal("wrong outage window")
	}
	if r.next(now, now.Add(time.Hour)) != time.Second {
		t.Fatal("healthy stream did not reset backoff")
	}
}

func TestShutdownDoesNotReportOutage(t *testing.T) {
	s, f := fixture(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan error, 1)
	wake := make(chan struct{}, 1)
	go func() { done <- s.poll(ctx, wake) }()
	f.in <- []telegram.Update{update(1, "test")}
	receive(t, wake)
	cancel()
	if err := receive(t, done); !errors.Is(err, context.Canceled) || s.offline.Load() {
		t.Fatalf("shutdown: %v, offline=%v", err, s.offline.Load())
	}
}
