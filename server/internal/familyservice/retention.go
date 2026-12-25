package familyservice

import (
	"context"
	"encoding/json"
	"log"
	"time"

	"github.com/andreyvit/automation/server/internal/familytg"
	bolt "go.etcd.io/bbolt"
)

const retention = 72 * time.Hour

// Never promote messages collected while the family thread was unavailable.
// The enable time also covers messages still waiting on Telegram at cutover.
func (s *Service) enable() error {
	return s.change(func(st *state, _ *bolt.Tx) error {
		if s.agent == nil || s.thread == "" || st.Thread != "" && st.Thread != s.thread {
			return invalid
		}
		st.Thread = s.thread
		if st.EnabledSince.IsZero() {
			st.EnabledSince = s.now().UTC()
		}
		st.ChatEnabled = true
		return nil
	})
}

func (s *Service) connect(ctx context.Context) error {
	for ctx.Err() == nil {
		check, cancel := context.WithTimeout(ctx, 15*time.Second)
		err := s.agent.CheckThread(check, s.thread)
		cancel()
		if err == nil {
			if err = s.enable(); err != nil {
				return err
			}
			return s.work(ctx)
		}
		log.Print("Family thread unavailable, chat remains disabled")
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(time.Minute):
		}
	}
	return nil
}

// Only decode update metadata. Prepared jobs can include large photos.
func expire(tx *bolt.Tx, now time.Time, move bool) (time.Time, error) {
	var next time.Time
	for _, name := range [][]byte{inbox, quarantine} {
		b := tx.Bucket(name)
		var remove [][]byte
		err := b.ForEach(func(k, v []byte) error {
			var u familytg.Update
			if string(name) == string(inbox) {
				var j struct{ Update familytg.Update }
				if err := json.Unmarshal(v, &j); err != nil {
					return err
				}
				u = j.Update
			} else if err := json.Unmarshal(v, &u); err != nil {
				return err
			}
			end := u.At.Add(retention)
			if !end.After(now) {
				remove = append(remove, key(u.ID))
				return nil
			}
			if move && string(name) == string(inbox) {
				if err := put(tx.Bucket(quarantine), k, u); err != nil {
					return err
				}
				remove = append(remove, key(u.ID))
			}
			if next.IsZero() || end.Before(next) {
				next = end
			}
			return nil
		})
		if err != nil {
			return next, err
		}
		for _, k := range remove {
			if err := b.Delete(k); err != nil {
				return next, err
			}
		}
	}
	return next, nil
}

func (s *Service) prune(ctx context.Context) error {
	for {
		now := s.now()
		var next time.Time
		if err := s.db.Update(func(tx *bolt.Tx) error {
			var err error
			next, err = expire(tx, now, false)
			return err
		}); err != nil {
			return err
		}
		var timer <-chan time.Time
		if !next.IsZero() {
			timer = time.After(next.Sub(now))
		}
		select {
		case <-timer:
		case <-s.cleanup:
		case <-ctx.Done():
			return nil
		}
	}
}
