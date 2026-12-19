package mobile

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"sync"
	"time"

	bolt "go.etcd.io/bbolt"
)

type State struct {
	Speed    int    `json:"speedTenths"`
	Bot      string `json:"botId"`
	Revision int64  `json:"switchRevision"`
}
type Change struct {
	Speed *int    `json:"speedTenths,omitempty"`
	Bot   *string `json:"botId,omitempty"`
}
type stateSignal struct {
	mu      sync.Mutex
	changed chan struct{}
}

var invalidChange = errors.New("invalid mobile state change")

// Subscribe and read under the same lock to avoid losing a concurrent switch.
// Multiple changes coalesce into the latest snapshot for slow readers.
func (a *API) update(p Change) (State, <-chan struct{}, error) {
	s := &a.signal
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.changed == nil {
		s.changed = make(chan struct{})
	}
	if p.Speed != nil && (*p.Speed < 5 || *p.Speed > 20) || p.Bot != nil && a.routes[*p.Bot] == "" {
		return State{}, nil, invalidChange
	}
	current := State{Speed: 15, Bot: "chief"}
	bucket, key := []byte("mobile.state"), []byte("current")
	err := a.db.View(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucket)
		if b == nil {
			return nil
		}
		return json.Unmarshal(b.Get(key), &current)
	})
	if err != nil {
		return State{}, nil, err
	}
	if a.routes[current.Bot] == "" {
		current.Bot = a.bundle.Bots[0].ID
	}
	if p.Bot == nil && (p.Speed == nil || *p.Speed == current.Speed) {
		return current, s.changed, nil
	}
	if p.Speed != nil {
		current.Speed = *p.Speed
	}
	if p.Bot != nil {
		current.Bot = *p.Bot
		current.Revision++
	}
	err = a.db.Update(func(tx *bolt.Tx) error {
		b, err := tx.CreateBucketIfNotExists(bucket)
		if err != nil {
			return err
		}
		raw, err := json.Marshal(current)
		if err != nil {
			return err
		}
		return b.Put(key, raw)
	})
	if err != nil {
		return State{}, nil, err
	}
	close(s.changed)
	s.changed = make(chan struct{})
	return current, s.changed, nil
}

func (a *API) patch(w http.ResponseWriter, r *http.Request) {
	if a.authenticate(w, r) == "" {
		return
	}
	var p Change
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024))
	d.DisallowUnknownFields()
	if d.Decode(&p) != nil || d.Decode(new(any)) != io.EOF || p.Bot == nil && p.Speed == nil {
		fail(w, 422, "invalid_request")
		return
	}
	state, _, err := a.update(p)
	if errors.Is(err, invalidChange) {
		fail(w, 422, "invalid_request")
		return
	}
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	reply(w, 200, state)
}

func (a *API) watch(w http.ResponseWriter, r *http.Request) {
	device := a.authenticate(w, r)
	if device == "" {
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/x-ndjson")
	ctl := http.NewResponseController(w)
	enc := json.NewEncoder(w)
	tick := time.NewTicker(8 * time.Second)
	defer tick.Stop()
	var changed <-chan struct{}
	for {
		var record any = struct{}{}
		if changed == nil {
			state, ch, err := a.update(Change{})
			if err != nil {
				return
			}
			record, changed = state, ch
		}
		_ = ctl.SetWriteDeadline(time.Now().Add(15 * time.Second))
		if enc.Encode(record) != nil || ctl.Flush() != nil {
			return
		}
		select {
		case <-r.Context().Done():
			return
		case <-tick.C:
		case <-changed:
			changed = nil
		}
		if !a.stillEnrolled(r, device) {
			return
		}
	}
}
