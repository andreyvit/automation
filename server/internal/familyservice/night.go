package familyservice

import (
	"context"
	"log"
	"time"

	"github.com/andreyvit/automation/server/internal/familynight"
	"github.com/andreyvit/automation/server/internal/familytg"
	bolt "go.etcd.io/bbolt"
)

type attempt struct {
	plan     familynight.Plan
	revision uint64
	cancel   context.CancelFunc
	done     chan struct{}
	snoozed  bool
	err      error
}

func helperDeadline(r familynight.Rules, night string, lastPoll time.Time) time.Time {
	loc, err := time.LoadLocation("Asia/Tbilisi")
	if err != nil {
		return time.Time{}
	}
	d, err := time.ParseInLocation("2006-01-02 15:04", night+" "+r.Cutoff, loc)
	if err != nil {
		return time.Time{}
	}
	cutoff := d.AddDate(0, 0, 1)
	health := lastPoll.Add(80 * time.Second)
	if health.Before(cutoff) {
		return health
	}
	return cutoff
}

func (s *Service) start(ctx context.Context, p familynight.Plan, rev uint64) *attempt {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	a := &attempt{plan: p, revision: rev, cancel: cancel, done: make(chan struct{})}
	go func() {
		defer close(a.done)
		if p.SendButton {
			_, a.err = s.tg.Send(ctx, "member", p.Text, [][]familytg.Button{{{Text: p.Button, Data: p.Callback}}})
		} else {
			a.snoozed, a.err = s.show(ctx, p.Text)
		}
	}()
	return a
}

// Keep network and helper calls outside transactions. Recompute the current
// slot after every wake, including retry and recovery from a missed timer.
func (s *Service) nights(ctx context.Context, health <-chan time.Time) error {
	var active *attempt
	defer func() {
		if active != nil {
			active.cancel()
			<-active.done
		}
	}()
	var lastPoll, retry time.Time
	var timer <-chan time.Time
	var done <-chan struct{}
	for {
		var finished *attempt
		select {
		case <-ctx.Done():
			return nil
		case lastPoll = <-health:
		case <-s.schedule:
		case <-timer:
		case <-done:
			finished = active
			active.cancel()
			active = nil
			done = nil
		}
		now := s.now()
		var p familynight.Plan
		var rev uint64
		var dispatch bool
		var deadline time.Time
		err := s.change(func(st *state, _ *bolt.Tx) error {
			c := &st.Active
			rev = c.Revision
			if a := finished; a != nil {
				if a.plan.SendButton {
					if a.err == nil {
						c.State.MarkButtonSent(a.plan.Night)
					} else if familytg.Rejected(a.err) {
						st.AttemptedNight = ""
					}
				} else if a.err == nil && a.revision == rev {
					c.State.Complete(c.Rules, a.plan, now, a.snoozed)
				}
				if a.err != nil && rev == a.revision {
					retry = now.Add(30 * time.Second)
					if a.plan.SendButton && familytg.Rejected(a.err) {
						retry = now.Add(time.Minute)
					}
					log.Print("bedtime delivery failed")
				}
			}
			p = c.State.Plan(c.Rules, now, lastPoll)
			deadline = helperDeadline(c.Rules, p.Night, lastPoll)
			if active != nil {
				if active.plan.Remind && !now.Before(deadline) {
					active.cancel()
				}
				if active.revision != rev || active.plan.Night != p.Night || !p.Remind && !p.SendButton {
					active.cancel()
				}
				return nil
			}
			if p.SendButton && st.AttemptedNight == p.Night {
				return nil
			}
			if p.Remind && !now.Before(deadline) {
				return nil
			}
			if (p.Remind || p.SendButton) && !lastPoll.IsZero() && now.Sub(lastPoll) <= 80*time.Second {
				if now.Before(retry) {
					p.Next = retry
					return nil
				}
				// A crash or lost send response must not produce another button.
				if p.SendButton {
					st.AttemptedNight = p.Night
				}
				dispatch = true
			}
			return nil
		})
		if err != nil {
			return err
		}
		timer = nil
		if dispatch {
			active = s.start(ctx, p, rev)
			done = active.done
		}
		if active == nil && !p.Next.IsZero() {
			timer = time.After(p.Next.Sub(now))
		}
		if active != nil && active.plan.Remind && now.Before(deadline) {
			timer = time.After(deadline.Sub(now))
		}
	}
}
