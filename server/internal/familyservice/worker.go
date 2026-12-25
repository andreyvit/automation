package familyservice

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/familyagent"
	"github.com/andreyvit/automation/server/internal/familynight"
	"github.com/andreyvit/automation/server/internal/familytg"
	"github.com/andreyvit/automation/server/internal/t3"
	bolt "go.etcd.io/bbolt"
)

// A rejected reply must not block unrelated turns. Keep actions within
// that reply ordered and wake when the first deferred send becomes due.
func (s *Service) nextJob(now time.Time) (job, time.Time, error) {
	var next time.Time
	var ready job
	err := s.db.View(func(tx *bolt.Tx) error {
		cur := tx.Bucket(inbox).Cursor()
		for k, v := cur.First(); k != nil; k, v = cur.Next() {
			var j job
			if err := json.Unmarshal(v, &j); err != nil {
				return err
			}
			if !j.RetryAt.After(now) {
				ready = j
				break
			}
			if next.IsZero() || j.RetryAt.Before(next) {
				next = j.RetryAt
			}
		}
		return nil
	})
	return ready, next, err
}

func (s *Service) work(ctx context.Context) error {
	backoff := time.Second
	for ctx.Err() == nil {
		j, next, err := s.nextJob(s.now())
		if err != nil {
			return err
		}
		if j.Update.Actor == "" {
			var timer <-chan time.Time
			if !next.IsZero() {
				timer = time.After(next.Sub(s.now()))
			}
			select {
			case <-ctx.Done():
				return nil
			case <-s.wake:
			case <-timer:
			}
			continue
		}
		retry, err := s.step(ctx, &j)
		if err != nil {
			return err
		}
		if retry {
			if backoff == time.Second {
				log.Print("family queue retry pending")
			}
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(backoff):
			}
			backoff = min(time.Minute, 2*backoff)
		} else {
			backoff = time.Second
		}
	}
	return nil
}

func (s *Service) updateJob(tx *bolt.Tx, j *job) error {
	b := tx.Bucket(inbox)
	k := key(j.Update.ID)
	if b.Get(k) == nil || s.now().Sub(j.Update.At) >= retention {
		return b.Delete(k)
	}
	return put(b, k, j)
}

func (s *Service) save(j *job) error {
	return s.db.Update(func(tx *bolt.Tx) error { return s.updateJob(tx, j) })
}

func (s *Service) notice(j *job, text string) error {
	if strings.HasPrefix(j.Update.Data, familynight.CallbackPrefix) {
		j.Actions = nil
		j.Ready = true
		return s.save(j)
	}
	j.Ready = true
	j.Actions = []familyagent.Action{{Text: text}}
	return s.save(j)
}

const failure = "Не получилось обработать сообщение. Попробуй ещё раз чуть позже."

func night(r familynight.Rules, t time.Time) string {
	var state familynight.State
	r.Enabled = true
	state.Skip(r, t)
	return state.Night
}

type binding struct {
	Expires  time.Time
	Night    string
	Revision uint64
}

func (b binding) valid(c familyagent.Context, now time.Time) bool {
	return now.Before(b.Expires) && b.Night == night(c.Rules, now) && b.Revision == c.Revision
}

func apply(st *state, j *job, r familyagent.Result, now time.Time) bool {
	c := &st.Active
	if !r.SkipTonight && !r.Arrived && r.Proposal == nil {
		return true
	}
	if c.Revision != j.Input.Revision {
		return false
	}
	if r.Proposal != nil {
		if st.Pending != nil && now.Sub(st.ProposedAt) <= 7*24*time.Hour || now.Sub(j.Input.Now) > 7*24*time.Hour {
			return false
		}
		st.Pending, st.ProposedAt = r.Proposal, now
		return true
	}
	at := j.Update.At
	if at.After(now) || night(c.Rules, at) != night(c.Rules, now) {
		return false
	}
	if r.SkipTonight {
		return c.State.Skip(c.Rules, now)
	}
	c.State.Plan(c.Rules, now, time.Time{})
	return c.State.Confirm(c.Rules, at, familynight.CallbackPrefix+c.State.Night).Accepted
}

func (s *Service) step(ctx context.Context, j *job) (bool, error) {
	u := j.Update
	remaining := u.At.Add(retention).Sub(s.now())
	if remaining <= 0 {
		return false, s.db.Update(func(tx *bolt.Tx) error { return tx.Bucket(inbox).Delete(key(u.ID)) })
	}
	ctx, cancel := context.WithTimeout(ctx, remaining)
	defer cancel()
	if u.Actor != "member" || s.thread == "" || s.agent == nil {
		return false, invalid
	}
	if u.CallbackID != "" {
		var stale bool
		if err := s.change(func(st *state, tx *bolt.Tx) error {
			stale = time.Since(u.At) > 24*time.Hour || night(st.Active.Rules, u.At) != night(st.Active.Rules, time.Now())
			if stale {
				return tx.Bucket(inbox).Delete(key(u.ID))
			}
			return nil
		}); err != nil || stale {
			return false, err
		}
	}
	if j.Ready {
		return s.deliver(ctx, j)
	}
	if j.Message.ID == "" {
		var msg bridge.Message
		if u.Unsupported {
			return false, s.notice(j, "Я понимаю текст, фотографии и голосовые сообщения.")
		}
		if u.CallbackID == "" {
			var e error
			msg, e = s.tg.Prepare(ctx, u)
			if e != nil {
				if ctx.Err() != nil || familytg.Retryable(e) {
					return true, nil
				}
				return false, s.notice(j, "Не получилось прочитать вложение. Пришли, пожалуйста, текстом.")
			}
		}
		return false, s.change(func(st *state, tx *bolt.Tx) error {
			j.Input = st.Active
			j.Input.Now = time.Now().UTC()
			j.Message = bridge.Message{Thread: s.thread, ID: fmt.Sprintf("family/%d", u.ID), Text: familyagent.Prompt(u, msg.Text, j.Input), Photos: msg.Photos}
			if j.Message.Text == "" {
				return invalid
			}
			return s.updateJob(tx, j)
		})
	}
	if j.Message.Thread != s.thread {
		return false, invalid
	}
	if j.RunID == "" {
		id, e := s.agent.Submit(ctx, j.Message)
		if errors.Is(e, t3.ErrRejected) {
			return false, s.notice(j, failure)
		}
		if e != nil || id == "" {
			return true, nil
		}
		j.RunID = id
		j.Update.Text, j.Update.PhotoID, j.Update.VoiceID = "", "", ""
		j.Message.Photos = nil
		j.Message.Text = ""
		return false, s.save(j)
	}
	answer, e := s.agent.Wait(ctx, s.thread, j.RunID, nil)
	if e != nil {
		return true, nil
	}
	r, e := familyagent.Parse(answer.Text, j.Input)
	if answer.Status != "completed" || e != nil || len(r.Actions) == 0 && u.CallbackID == "" {
		return false, s.notice(j, failure)
	}
	err := s.change(func(st *state, tx *bolt.Tx) error {
		now := s.now().UTC()
		if now.Sub(u.At) >= retention {
			return tx.Bucket(inbox).Delete(key(u.ID))
		}
		j.Ready, j.Actions = true, r.Actions
		if u.CallbackID != "" && (now.Sub(u.At) > 24*time.Hour || night(st.Active.Rules, u.At) != night(st.Active.Rules, now)) {
			j.Actions = nil
		} else if !apply(st, j, r, now) {
			j.Actions = []familyagent.Action{{Text: "Не удалось внести изменение. Пожалуйста, повтори запрос позже."}}
		}
		return s.updateJob(tx, j)
	})
	if err == nil && (r.SkipTonight || r.Arrived) {
		signal(s.schedule)
	}
	return false, err
}

// Consume before calling Telegram. Restore only on an explicit rejection
// known to be safe for retry. A lost response cannot be reconciled.
func (s *Service) deliver(ctx context.Context, j *job) (bool, error) {
	u := j.Update
	if len(j.Actions) == 0 {
		return false, s.db.Update(func(tx *bolt.Tx) error { return tx.Bucket(inbox).Delete(key(u.ID)) })
	}
	pending := *j
	a := j.Actions[0]
	j.Actions = j.Actions[1:]
	j.SendRetries, j.RetryAt = 0, time.Time{}
	if e := s.save(j); e != nil {
		return false, e
	}
	id, e := s.tg.Send(ctx, u.Actor, a.Text, a.Buttons)
	if familytg.Rejected(e) {
		return false, s.deferRejected(&pending)
	}
	if e != nil {
		log.Print("Telegram send unconfirmed, suppressing retry")
		return false, nil
	}
	if len(a.Buttons) == 0 {
		return false, nil
	}
	return false, s.db.Update(func(tx *bolt.Tx) error {
		bkt := tx.Bucket(bindings)
		now := time.Now().UTC()
		// Expire unused keyboards as new ones arrive. No cleanup timer needed.
		var expired [][]byte
		if err := bkt.ForEach(func(k, v []byte) error {
			var b binding
			if e := json.Unmarshal(v, &b); e != nil {
				return e
			}
			if !now.Before(b.Expires) {
				expired = append(expired, bytes.Clone(k))
			}
			return nil
		}); err != nil {
			return err
		}
		for _, k := range expired {
			if err := bkt.Delete(k); err != nil {
				return err
			}
		}
		bind := binding{now.Add(24 * time.Hour), night(j.Input.Rules, u.At), j.Input.Revision}
		for _, row := range a.Buttons {
			for _, b := range row {
				if err := put(bkt, buttonKey(u.Actor, id, b.Data), bind); err != nil {
					return err
				}
			}
		}
		return nil
	})
}

// The initial attempt and at most two delayed retries survive restarts.
// The pre-send commit already advanced to the next action on exhaustion.
func (s *Service) deferRejected(j *job) error {
	if j.SendRetries >= 2 {
		log.Print("Telegram reply rejected after three attempts")
		return nil
	}
	j.SendRetries++
	j.RetryAt = s.now().UTC().Add(time.Minute)
	return s.save(j)
}
