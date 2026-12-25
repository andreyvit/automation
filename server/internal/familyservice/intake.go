package familyservice

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/andreyvit/automation/server/internal/familynight"
	"github.com/andreyvit/automation/server/internal/familytg"
	bolt "go.etcd.io/bbolt"
	"golang.org/x/sync/errgroup"
)

type tap struct {
	u     familytg.Update
	text  string
	clear bool
}

func key(id int64) []byte { return []byte(fmt.Sprintf("%020d", id)) }

func buttonKey(actor string, id int64, data string) []byte {
	return []byte(fmt.Sprintf("%s/%d/%s", actor, id, data))
}

func (s *Service) accept(batch []familytg.Update, now time.Time) (int64, []tap, error) {
	var offset int64
	var answers []tap
	slices.SortFunc(batch, func(a, b familytg.Update) int { return cmp.Compare(a.ID, b.ID) })
	err := s.change(func(st *state, tx *bolt.Tx) error {
		for _, u := range batch {
			if u.ID < st.Offset {
				continue
			}
			st.Offset = u.ID + 1
			if u.Actor == "owner" {
				st.DiscardedOwner++
			}
			if u.Actor != "member" {
				continue
			}
			if now.Sub(u.At) >= retention {
				continue
			}
			if u.CallbackID == "" && u.At.Before(s.cutoff) {
				if e := put(tx.Bucket(quarantine), key(u.ID), u); e != nil {
					return e
				}
				continue
			}
			if u.CallbackID == "" && !u.Unsupported && !st.ChatEnabled && !u.At.Before(s.started) && !u.At.After(now) && now.Sub(u.At) <= 2*time.Minute && now.Sub(st.LastHolding) >= time.Hour {
				st.LastHolding = now
				answers = append(answers, tap{u: u, text: "Спасибо, я сохранил сообщение 💛 Чат пока настраивается. Если уже пришла кнопка на сегодня, она работает."})
			}
			if u.CallbackID != "" {
				a := tap{u: u, text: "Эта кнопка уже не действует."}
				valid := false
				if strings.HasPrefix(u.Data, familynight.CallbackPrefix) {
					c := st.Active.State.Confirm(st.Active.Rules, now, u.Data)
					a.text, a.clear = c.Text, c.Accepted
					valid = c.Accepted && !c.Duplicate
				} else {
					b := tx.Bucket(bindings)
					k := buttonKey(u.Actor, u.MessageID, u.Data)
					if value := b.Get(k); value != nil {
						var bind binding
						valid = json.Unmarshal(value, &bind) == nil && bind.valid(st.Active, now)
						if valid {
							a.text, a.clear = "", true
						}
						prefix := buttonKey(u.Actor, u.MessageID, "")
						cur := b.Cursor()
						for k, _ := cur.Seek(prefix); bytes.HasPrefix(k, prefix); k, _ = cur.Seek(prefix) {
							if err := cur.Delete(); err != nil {
								return err
							}
						}
					}
				}
				answers = append(answers, a)
				if !valid {
					continue
				}
			}
			if !st.ChatEnabled || u.At.Before(st.EnabledSince) {
				if err := put(tx.Bucket(quarantine), key(u.ID), u); err != nil {
					return err
				}
				continue
			}
			if err := put(tx.Bucket(inbox), key(u.ID), job{Update: u}); err != nil {
				return err
			}
		}
		offset = st.Offset
		return nil
	})
	return offset, answers, err
}

func (s *Service) poll(ctx context.Context, health chan<- time.Time) error {
	offset, _, err := s.accept(nil, time.Now())
	if err != nil {
		return err
	}
	var tasks sync.WaitGroup
	defer tasks.Wait()
	backoff := time.Second
	for ctx.Err() == nil {
		batch, e := s.tg.Poll(ctx, offset)
		if errors.Is(e, familytg.ErrConflict) {
			return e
		}
		if e != nil {
			if backoff == time.Second {
				log.Print("Telegram polling unavailable")
			}
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(backoff):
			}
			backoff = min(time.Minute, backoff*2)
			continue
		}
		backoff = time.Second
		now := s.now()
		if len(batch) > 0 {
			var answers []tap
			offset, answers, err = s.accept(batch, now)
			if err != nil {
				return err
			}
			signal(s.schedule)
			for _, a := range answers {
				tasks.Go(func() {
					ack, cancel := context.WithTimeout(ctx, 8*time.Second)
					defer cancel()
					if a.u.CallbackID == "" {
						_, _ = s.tg.Send(ack, a.u.Actor, a.text, nil)
						return
					}
					if s.tg.Answer(ack, a.u.CallbackID, a.text) != nil {
						log.Print("callback answer failed")
					}
					if a.clear {
						_ = s.tg.Clear(ack, a.u.Actor, a.u.MessageID)
					}
				})
			}
			signal(s.wake)
			signal(s.cleanup)
		}
		if len(batch) < 100 {
			select {
			case health <- now:
			case <-ctx.Done():
				return nil
			}
		}
	}
	return nil
}

func (s *Service) Run(ctx context.Context) error {
	g, ctx := errgroup.WithContext(ctx)
	health := make(chan time.Time)
	g.Go(func() error { return s.prune(ctx) })
	g.Go(func() error { return s.poll(ctx, health) })
	g.Go(func() error { return s.nights(ctx, health) })
	if s.thread != "" && s.agent != nil {
		g.Go(func() error { return s.connect(ctx) })
	}
	return g.Wait()
}
