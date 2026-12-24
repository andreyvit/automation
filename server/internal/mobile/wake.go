package mobile

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"net/http"
	"time"
)

// Private active record, plus a text-free tombstone per incident for idempotency.
var wakes = []byte("wake-v1")
var activeWake = []byte{0}

type wakeJob struct {
	Alert       Alert
	ID          string
	Until, Next time.Time
}
type WakeStatus struct {
	ID       string    `json:"alertId"`
	State    string    `json:"state"`
	Until    time.Time `json:"expiresAt"`
	Attempts int       `json:"attempts"`
	Accepted int       `json:"apnsAcceptances"`
}

func wakeRead(b *bolt.Bucket) (j wakeJob, err error) {
	if b != nil && b.Get(activeWake) != nil {
		err = json.Unmarshal(b.Get(activeWake), &j)
	}
	return
}
func wakeWrite(b *bolt.Bucket, k []byte, v any) error {
	raw, e := json.Marshal(v)
	if e != nil {
		return e
	}
	return b.Put(k, raw)
}
func (a *API) signalWake() {
	select {
	case a.wakeChanged <- struct{}{}:
	default:
	}
}
func (a *API) wake(w http.ResponseWriter, r *http.Request) {
	if !a.isSender(r) {
		fail(w, 403, "forbidden")
		return
	}
	var v Alert
	raw, e := readPush(r)
	if e != nil || json.Unmarshal(raw, &v) != nil || v.payload() == nil || v.TTL < 30 || v.TTL > 900 || a.routes[v.BotID] == "" {
		fail(w, 422, "invalid_wake")
		return
	}
	now := a.now().UTC()
	var id [16]byte
	rand.Read(id[:])
	j := wakeJob{v, hex.EncodeToString(id[:]), now.Add(time.Duration(v.TTL) * time.Second), now}
	if len(j.payload()) > 4096 {
		fail(w, 422, "oversize")
		return
	}
	s := WakeStatus{ID: v.AlertID, State: "scheduled", Until: j.Until}
	busy := false
	e = a.db.Update(func(tx *bolt.Tx) error {
		b, e := tx.CreateBucketIfNotExists(wakes)
		if e != nil {
			return e
		}
		if old := b.Get([]byte(v.AlertID)); old != nil {
			return json.Unmarshal(old, &s)
		}
		if b.Get(activeWake) != nil {
			busy = true
			return nil
		}
		if e = wakeWrite(b, activeWake, j); e != nil {
			return e
		}
		return wakeWrite(b, []byte(v.AlertID), s)
	})
	if e != nil {
		fail(w, 500, "storage_error")
		return
	}
	if busy {
		fail(w, 409, "wake_in_progress")
		return
	}
	a.signalWake()
	reply(w, 202, s)
}
func (j wakeJob) payload() []byte {
	var obj map[string]any
	if json.Unmarshal(j.Alert.payload(), &obj) != nil {
		return nil
	}
	aps := obj["aps"].(map[string]any)
	aps["category"] = "WAKE_UP"
	aps["sound"] = "Wake.wav"
	aps["content-available"] = 1
	obj["wakeId"] = j.ID
	obj["wakeUntil"] = j.Until.Unix()
	raw, _ := json.Marshal(obj)
	return raw
}
func finishWake(b *bolt.Bucket, j wakeJob, state string) error {
	var s WakeStatus
	k := []byte(j.Alert.AlertID)
	if e := json.Unmarshal(b.Get(k), &s); e != nil {
		return e
	}
	s.State = state
	if e := wakeWrite(b, k, s); e != nil {
		return e
	}
	return b.Delete(activeWake)
}
func (a *API) ackWake(w http.ResponseWriter, r *http.Request) {
	if a.authenticate(w, r) == "" {
		return
	}
	var v struct{ WakeID string }
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 256)).Decode(&v) != nil || len(v.WakeID) != 32 {
		fail(w, 422, "invalid_ack")
		return
	}
	err := a.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(wakes)
		j, e := wakeRead(b)
		if e != nil || j.ID != v.WakeID {
			return e
		}
		return finishWake(b, j, "acknowledged")
	})
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	a.signalWake()
	w.WriteHeader(204)
}
func (a *API) ServeWake(ctx context.Context) {
	for ctx.Err() == nil {
		next, err := a.wakeStep(ctx)
		var timer <-chan time.Time
		if err != nil {
			timer = time.After(10 * time.Second)
		} else if !next.IsZero() {
			timer = time.After(time.Until(next))
		}
		select {
		case <-ctx.Done():
			return
		case <-a.wakeChanged:
		case <-timer:
		}
	}
}
func (a *API) wakeStep(ctx context.Context) (time.Time, error) {
	var j wakeJob
	var targets []registration
	now := a.now().UTC()
	err := a.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(wakes)
		var e error
		j, e = wakeRead(b)
		if e != nil || j.ID == "" {
			return e
		}
		if !now.Before(j.Until) {
			j.Next = time.Time{}
			return finishWake(b, j, "expired")
		}
		if now.Before(j.Next) {
			return nil
		}
		j.Next = now.Add(45 * time.Second)
		if j.Next.After(j.Until) {
			j.Next = j.Until
		}
		if e = wakeWrite(b, activeWake, j); e != nil {
			return e
		}
		if d := tx.Bucket(registrations); d != nil {
			return d.ForEach(func(_, raw []byte) error {
				var reg registration
				if e := json.Unmarshal(raw, &reg); e != nil {
					return e
				}
				if reg.DeviceToken != "" {
					targets = append(targets, reg)
				}
				return nil
			})
		}
		return nil
	})
	if err != nil || len(targets) == 0 {
		return j.Next, err
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	accepted := 0
	payload := j.payload()
	for _, d := range targets {
		v := j.Alert
		v.AlertID = j.ID
		v.TTL = min(40, int(j.Until.Sub(a.now()).Seconds()))
		if v.TTL < 1 || ctx.Err() != nil {
			break
		}
		if a.push.send(ctx, d, v, payload).Status == "accepted_by_apns" {
			accepted++
		}
	}
	return j.Next, a.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(wakes)
		k := []byte(j.Alert.AlertID)
		var s WakeStatus
		if e := json.Unmarshal(b.Get(k), &s); e != nil {
			return e
		}
		s.Attempts++
		s.Accepted += accepted
		return wakeWrite(b, k, s)
	})
}
