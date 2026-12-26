package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	bolt "go.etcd.io/bbolt"
)

func earlier(a, b time.Time) time.Time {
	if a.IsZero() || !b.IsZero() && b.Before(a) {
		return b
	}
	return a
}

func (a *API) signalWake() {
	select {
	case a.wakeChanged <- struct{}{}:
	default:
	}
}

func (a *API) ServeWake(ctx context.Context) {
	for ctx.Err() == nil {
		next, err := a.wakeStep(ctx)
		var timer <-chan time.Time
		if err != nil {
			timer = time.After(10 * time.Second)
		} else if !next.IsZero() {
			timer = time.After(next.Sub(a.now()))
		}
		select {
		case <-ctx.Done():
			return
		case <-a.wakeChanged:
		case <-timer:
		}
	}
}

// Reserve the next retry before HTTP. After downtime send at most one
// overdue alarm, never a burst of missed ones.
func (a *API) wakeStep(ctx context.Context) (time.Time, error) {
	var due pageJob
	var pending []pageJob
	var stops []pageStop
	var next time.Time
	err := a.changePages(func(tx *bolt.Tx, jobs []pageJob, now time.Time) error {
		if b := tx.Bucket(pendingStops); b != nil {
			if err := b.ForEach(func(_, raw []byte) error {
				var stop pageStop
				if err := json.Unmarshal(raw, &stop); err != nil {
					return err
				}
				stops = append(stops, stop)
				return nil
			}); err != nil {
				return err
			}
		}
		for _, j := range jobs {
			if j.InitialPending {
				pending = append(pending, j)
			} else if !j.Next.IsZero() && !now.Before(j.Next) {
				interval := 45 * time.Second
				if j.Slow || (!j.Milestone.IsZero() && !now.Add(interval).Before(j.Milestone)) {
					interval = 5 * time.Minute
				}
				j.Next = now.Add(interval)
				if err := j.save(tx); err != nil {
					return err
				}
				due = j
			}
			next = earlier(next, earlier(j.Until, earlier(j.Next, j.Milestone)))
		}
		return nil
	})
	if err != nil {
		return next, err
	}
	// A failed stop must not consume a reserved loud retry for another page.
	var stopErr error
	for i := range stops {
		stop := &stops[i]
		if _, err := a.dispatchPage(ctx, &stop.Job, false, stop.Reason); err != nil {
			stopErr = err
		}
	}
	if due.ID != "" {
		_, err = a.dispatchPage(ctx, &due, true, "")
	}
	for i := range pending {
		if err != nil || ctx.Err() != nil {
			break
		}
		j := &pending[i]
		_, err = a.dispatchPage(ctx, j, false, "")
		next = earlier(next, j.Next)
	}
	return next, errors.Join(err, stopErr)
}
