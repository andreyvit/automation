package bot

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/t3"
	"github.com/andreyvit/automation/server/internal/telegram"
	bolt "go.etcd.io/bbolt"
)

type Telegram interface {
	Poll(context.Context, int64) ([]telegram.Update, error)
	Prepare(context.Context, []telegram.Update) (bridge.Message, error)
	Send(context.Context, int64, string) (int64, error)
}

type Service struct {
	Config
	db       *bolt.DB
	tg       Telegram
	t3       bridge.Client
	failures atomic.Int64
	offline  atomic.Bool
}

func New(c Config, db *bolt.DB, tg Telegram, t3 bridge.Client) (*Service, error) {
	if err := c.init(db); err != nil {
		return nil, err
	}
	return &Service{Config: c, db: db, tg: tg, t3: t3}, nil
}

func (s *Service) Status() map[string]any {
	count := 0
	err := s.db.View(func(tx *bolt.Tx) error { count = tx.Bucket(jobs).Stats().KeyN; return nil })
	return map[string]any{"pending": count, "storage_ok": err == nil, "failures_since_start": s.failures.Load(), "telegram_offline": s.offline.Load(), "test": !s.Live}
}

func pause(ctx context.Context, d time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(d):
		return true
	}
}

func (s *Service) poll(ctx context.Context, wake chan struct{}) error {
	var n int64
	if err := s.db.View(func(tx *bolt.Tx) error { n = number(tx.Bucket(state).Get(offset)); return nil }); err != nil {
		return err
	}
	delay := time.Second
	for ctx.Err() == nil {
		updates, err := s.tg.Poll(ctx, n)
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if !s.offline.Swap(true) {
				log.Printf("Telegram polling failed: %v", err)
			}
			if !pause(ctx, delay) {
				break
			}
			delay = min(30*time.Second, 2*delay)
			continue
		}
		if s.offline.Swap(false) {
			log.Print("Telegram polling resumed")
		}
		delay = time.Second
		if len(updates) == 0 {
			continue
		}
		n, err = s.intake(s.db, updates, time.Time{})
		if err != nil {
			return err
		}
		select {
		case wake <- struct{}{}:
		default:
		}
	}
	return ctx.Err()
}

type work struct {
	id int64
	j  job
}
type done struct {
	id  int64
	err error
}

// Run starts work only on intake, completion, restart or an album deadline.
// A run waiting for its result does not prevent subsequent T3 submissions.
func (s *Service) Run(parent context.Context) error {
	ctx, cancel := context.WithCancel(parent)
	var wg sync.WaitGroup
	defer func() { cancel(); wg.Wait() }()
	wake := make(chan struct{}, 1)
	finished := make(chan done)
	failed := make(chan error, 1)
	wg.Go(func() { failed <- s.poll(ctx, wake) })
	busy := map[int64]string{}
	for {
		held := map[string]bool{}
		for _, route := range busy {
			if route != "" {
				held[route] = true
			}
		}
		var start []work
		var earliest time.Time
		err := s.db.View(func(tx *bolt.Tx) error {
			return tx.Bucket(jobs).ForEach(func(k, v []byte) error {
				id := number(k)
				if _, ok := busy[id]; ok {
					return nil
				}
				var j job
				if err := json.Unmarshal(v, &j); err != nil {
					return err
				}
				if j.Run == "" && j.Notice == "" && !j.Sending {
					if held[j.Route] {
						return nil
					}
					held[j.Route] = true
					if time.Now().Before(j.After) {
						if earliest.IsZero() || j.After.Before(earliest) {
							earliest = j.After
						}
						return nil
					}
				}
				start = append(start, work{id, j})
				return nil
			})
		})
		if err != nil {
			return err
		}
		for _, w := range start {
			route := ""
			if w.j.Run == "" && w.j.Notice == "" {
				route = w.j.Route
			}
			busy[w.id] = route
			wg.Go(func() {
				err := s.process(ctx, w.id, w.j)
				select {
				case finished <- done{w.id, err}:
				case <-ctx.Done():
				}
			})
		}
		var timer <-chan time.Time
		if !earliest.IsZero() {
			timer = time.After(time.Until(earliest))
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-failed:
			return err
		case <-timer:
		case <-wake:
		case result := <-finished:
			if result.err != nil {
				return result.err
			}
			delete(busy, result.id)
		}
	}
}

func (s *Service) store(id int64, j job) error {
	return s.db.Update(func(tx *bolt.Tx) error { return save(tx.Bucket(jobs), key(id), j) })
}

// Never copy backend error strings to Telegram. A protocol failure can
// occur after commit, so the user must check before sending again.
func permanentFailure(err error) string {
	switch {
	case errors.Is(err, t3.ErrAuth):
		return "T3 authentication failed. Check pairing and thread history."
	case errors.Is(err, t3.ErrProtocol):
		return "Unexpected T3 response. Check version and thread history."
	case errors.Is(err, t3.ErrRejected):
		return "T3 rejected a request. Check the destination and thread history."
	}
	return ""
}

// A long healthy subscription starts a new outage budget. Never put a
// deadline on a healthy run just because it reconnected earlier.
type reconnect struct {
	until time.Time
	delay time.Duration
}

func (r *reconnect) next(start, now time.Time) time.Duration {
	if r.until.IsZero() || now.Sub(start) >= time.Minute {
		r.until = now.Add(90 * time.Second)
		r.delay = time.Second
	}
	delay := min(r.delay, r.until.Sub(now))
	r.delay = min(15*time.Second, 2*r.delay)
	return delay
}

func (s *Service) process(ctx context.Context, id int64, j job) error {
	if !j.After.IsZero() {
		// An intake transaction may have extended or rejected the album since
		// the scheduler read it. Claim the latest group before any I/O.
		claimed := false
		err := s.db.Update(func(tx *bolt.Tx) error {
			q := tx.Bucket(jobs)
			var current job
			if err := json.Unmarshal(q.Get(key(id)), &current); err != nil {
				return err
			}
			if current.After.IsZero() || time.Now().Before(current.After) {
				return nil
			}
			current.After = time.Time{}
			j = current
			claimed = true
			return save(q, key(id), j)
		})
		if err != nil || !claimed {
			return err
		}
	}
	if j.Sending {
		// An interrupted send may have reached Telegram. Warn once instead
		// of repeating private content or already delivered chunks.
		s.failures.Add(1)
		return s.warn(ctx, id, j.Route)
	}
	if j.Notice != "" {
		return s.send(ctx, id, j.Route, j.Notice)
	}
	if j.Run != "" {
		var result bridge.Result
		var err error
		var outage reconnect
		for {
			start := time.Now()
			result, err = s.t3.Wait(ctx, s.Routes[j.Route], j.Run, nil)
			if err == nil || ctx.Err() != nil {
				break
			}
			if reason := permanentFailure(err); reason != "" {
				return s.problem(ctx, id, j.Route, reason)
			}
			delay := outage.next(start, time.Now())
			if delay == time.Second {
				log.Print("T3 result stream disconnected, reconnecting")
			}
			if delay <= 0 || !pause(ctx, delay) {
				break
			}
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err != nil {
			return s.problem(ctx, id, j.Route, "Lost connection while waiting. Check T3.")
		}
		text := result.Text
		if result.Status != "completed" || strings.TrimSpace(text) == "" {
			text = "Run status: " + result.Status + "\n" + result.Link
		}
		return s.send(ctx, id, j.Route, text)
	}
	if j.Ready == nil {
		prep, cancel := context.WithDeadline(ctx, j.Deadline)
		if prep.Err() != nil {
			cancel()
			return s.problem(ctx, id, j.Route, "Message expired before preparation.")
		}
		msg, err := s.tg.Prepare(prep, j.Updates)
		cancel()
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err != nil {
			log.Printf("Telegram media preparation failed: %v", err)
			return s.problem(ctx, id, j.Route, "Could not prepare message. Please resend.")
		}
		msg.ID = s.messageID(id)
		msg.Thread = s.Routes[j.Route]
		j.Updates = nil
		j.Ready = &msg
		j.Deadline = time.Now().Add(90 * time.Second)
		if err := s.store(id, j); err != nil {
			return err
		}
	}
	send, cancel := context.WithDeadline(ctx, j.Deadline)
	defer cancel()
	for delay := time.Second; send.Err() == nil; delay = min(delay*2, 15*time.Second) {
		run, err := s.t3.Submit(send, *j.Ready)
		if reason := permanentFailure(err); reason != "" {
			return s.problem(ctx, id, j.Route, reason)
		}
		if err == nil && run != "" {
			return s.store(id, job{Route: j.Route, Run: run})
		}
		if delay == time.Second && ctx.Err() == nil {
			log.Print("T3 submission unconfirmed, retrying")
		}
		if !pause(send, delay) {
			break
		}
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return s.problem(ctx, id, j.Route, "Delivery unconfirmed. Check T3 before resending.")
}

func (s *Service) problem(ctx context.Context, id int64, route, text string) error {
	s.failures.Add(1)
	log.Print(text) // fixed diagnostic only, never the submitted message
	return s.send(ctx, id, route, text)
}

func (s *Service) remove(id int64) error {
	return s.db.Update(func(tx *bolt.Tx) error { return tx.Bucket(jobs).Delete(key(id)) })
}

func (s *Service) warn(ctx context.Context, id int64, route string) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	// A warning itself must not recursively generate warnings.
	if err := s.Notify(ctx, route, "A reply may be missing or incomplete. Check T3 and /where."); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		log.Print("Telegram recovery notice could not be confirmed")
	}
	return s.remove(id)
}

func (s *Service) send(ctx context.Context, id int64, route, text string) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err := s.store(id, job{Route: route, Sending: true}); err != nil {
		return err
	}
	if err := s.Notify(ctx, route, text); err != nil {
		log.Print("Telegram reply unconfirmed; suppressing automatic replay")
		s.failures.Add(1)
		return s.warn(ctx, id, route)
	}
	return s.remove(id)
}

func (s *Service) Notify(ctx context.Context, route, text string) error {
	label := route
	if label == "" {
		label = "server"
	}
	if !s.Live {
		label = "TEST " + label
	}
	for len(text) > 0 {
		// Stay under 4096 UTF-16 units even for non-BMP characters.
		end := 0
		for i := range text {
			if i > 3800 {
				break
			}
			end = i
		}
		if len(text) <= 3800 {
			end = len(text)
		}
		if end == 0 {
			return errors.New("invalid reply")
		}
		mid, err := s.tg.Send(ctx, s.Owner, "["+label+"] "+text[:end])
		if err != nil {
			return err
		}
		if route != "" {
			if err := s.db.Update(func(tx *bolt.Tx) error { return tx.Bucket(replies).Put(key(mid), []byte(route)) }); err != nil {
				return err
			}
		}
		text = text[end:]
	}
	return nil
}
