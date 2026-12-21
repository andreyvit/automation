package mobile

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	bolt "go.etcd.io/bbolt"
)

type pushService struct {
	token string
	mu    sync.Mutex // serialize registration and dispatch, never hold a DB transaction over HTTP
	send  func(context.Context, registration, Alert, []byte) Result
}

func (a *API) ConfigurePush(dir string) error {
	b, e := os.ReadFile(filepath.Join(dir, "alerts.token"))
	if errors.Is(e, os.ErrNotExist) {
		return nil
	}
	if e != nil || len(strings.TrimSpace(string(b))) != 64 {
		return errors.New("invalid alerts.token")
	}
	a.push.token = strings.TrimSpace(string(b))
	sender := &provider{dir: dir, client: &http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	a.push.send = sender.send
	return nil
}

func (a *API) isSender(r *http.Request) bool {
	return a.push.token != "" && len(r.Header.Values("Authorization")) == 1 && subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+a.push.token)) == 1
}

type registration struct {
	DeviceToken, APNSEnvironment, BundleID, DeviceName, AppVersion string
	UpdatedAt                                                      time.Time
}

var registrations = []byte("mobile.push")
var alerts = []byte("mobile.alerts")
var hexToken = regexp.MustCompile("^[0-9a-f]{64,200}$")
var bundleID = regexp.MustCompile("^[a-zA-Z0-9-]+([.][a-zA-Z0-9-]+)+$")

func nonempty(ss ...string) bool {
	for _, s := range ss {
		if strings.TrimSpace(s) == "" {
			return false
		}
	}
	return true
}

func (a *API) registerPush(w http.ResponseWriter, r *http.Request) {
	id := a.authenticate(w, r)
	if id == "" {
		return
	}
	path := r.PathValue("id")
	var d registration
	raw, e := readPush(r)
	if !uuid.MatchString(path) || e != nil || json.Unmarshal(raw, &d) != nil || !hexToken.MatchString(d.DeviceToken) || len(d.DeviceToken)%2 != 0 || !bundleID.MatchString(d.BundleID) || !nonempty(d.DeviceName, d.AppVersion) || d.UpdatedAt.IsZero() || (d.APNSEnvironment != "sandbox" && d.APNSEnvironment != "production") {
		fail(w, 422, "invalid_registration")
		return
	}
	if !strings.EqualFold(path, id) {
		fail(w, 403, "forbidden")
		return
	}
	a.push.mu.Lock()
	defer a.push.mu.Unlock()
	if !a.stillEnrolled(r, id) {
		fail(w, 401, "invalid_token")
		return
	}
	var stale time.Time
	err := a.db.Update(func(tx *bolt.Tx) error {
		b, e := tx.CreateBucketIfNotExists(registrations)
		if e != nil {
			return e
		}
		var detach []string
		if e = b.ForEach(func(k, v []byte) error {
			var old registration
			if err := json.Unmarshal(v, &old); err != nil {
				return err
			}
			if string(k) == id && old.UpdatedAt.After(d.UpdatedAt) {
				stale = old.UpdatedAt
			}
			if string(k) != id && old.DeviceToken == d.DeviceToken {
				detach = append(detach, string(k))
			}
			return nil
		}); e != nil || !stale.IsZero() {
			return e
		}
		for _, key := range detach {
			if e = deactivate(b, key); e != nil {
				return e
			}
		}
		data, _ := json.Marshal(d)
		return b.Put([]byte(id), data)
	})
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if !stale.IsZero() {
		reply(w, 409, map[string]any{"error": map[string]any{"code": "stale_registration", "message": "Older device registration", "currentUpdatedAt": stale}})
		return
	}
	reply(w, 200, map[string]any{"installationID": path, "apnsEnvironment": d.APNSEnvironment, "registeredAt": a.now().UTC()})
}

func deactivate(b *bolt.Bucket, id string) error {
	var d registration
	if err := json.Unmarshal(b.Get([]byte(id)), &d); err != nil {
		return err
	}
	d.DeviceToken = ""
	raw, _ := json.Marshal(d)
	return b.Put([]byte(id), raw)
}

type Alert struct {
	AlertID       string `json:"alertId"`
	BotID         string `json:"botId"`
	EnvironmentID string `json:"environmentId"`
	ThreadID      string `json:"threadId"`
	Title         string `json:"title"`
	Body          string `json:"body"`
	TTL           int    `json:"ttlSeconds"`
	Level         string `json:"interruptionLevel"`
}

type Result struct {
	ID          string     `json:"installationID"`
	Environment string     `json:"apnsEnvironment"`
	Status      string     `json:"status"`
	APNSID      string     `json:"apnsId,omitempty"`
	AcceptedAt  *time.Time `json:"acceptedAt,omitempty"`
}
type Summary struct {
	ID       string   `json:"alertId"`
	Replay   bool     `json:"deduplicated"`
	Accepted int      `json:"acceptedByApnsCount"`
	Failed   int      `json:"failedCount"`
	Note     string   `json:"deliveryNote"`
	Results  []Result `json:"results"`
}

func (v Alert) payload() []byte {
	if !nonempty(v.AlertID, v.BotID, v.EnvironmentID, v.ThreadID, v.Title, v.Body) || v.Level != "time-sensitive" || v.TTL < 1 || v.TTL > 86400 || len(v.AlertID) > 64 || strings.ContainsAny(v.AlertID, "\r\n\x00") {
		return nil
	}
	data, _ := json.Marshal(map[string]any{
		"aps":     map[string]any{"alert": map[string]string{"title": v.Title, "body": v.Body}, "sound": "default", "interruption-level": v.Level, "category": "URGENT_BOT_ALERT"},
		"alertId": v.AlertID, "botId": v.BotID, "environmentId": v.EnvironmentID, "threadId": v.ThreadID, "deepLink": "automationmobile://bot/" + url.PathEscape(v.BotID) + "?alert=" + url.QueryEscape(v.AlertID),
	})
	if len(data) > 4096 {
		return nil
	}
	return data
}

func (a *API) alert(w http.ResponseWriter, r *http.Request) {
	if !a.isSender(r) {
		if a.authenticate(w, r) != "" {
			fail(w, 403, "forbidden")
		}
		return
	}
	var v Alert
	raw, e := readPush(r)
	if e != nil || json.Unmarshal(raw, &v) != nil {
		fail(w, 422, "invalid_alert")
		return
	}
	payload := v.payload()
	if payload == nil {
		fail(w, 422, "invalid_alert")
		return
	}
	a.push.mu.Lock()
	defer a.push.mu.Unlock()
	var targets []registration
	key := []byte(v.AlertID)
	s := Summary{ID: v.AlertID, Note: "apns_accepted_not_delivery_confirmed", Results: []Result{}}
	// Reserve before contacting Apple. A crash leaves an unknown outcome,
	// never permission to send the same alert again.
	pending := false
	err := a.db.Update(func(tx *bolt.Tx) error {
		b, e := tx.CreateBucketIfNotExists(alerts)
		if e != nil {
			return e
		}
		if old := b.Get(key); old != nil {
			if string(old) == "pending" {
				pending = true
				return nil
			}
			if e = json.Unmarshal(old, &s); e != nil {
				return e
			}
			s.Replay = true
			return nil
		}
		if d := tx.Bucket(registrations); d != nil {
			if e = d.ForEach(func(k, raw []byte) error {
				var reg registration
				if err := json.Unmarshal(raw, &reg); err != nil {
					return err
				}
				if reg.DeviceToken != "" {
					targets = append(targets, reg)
					s.Results = append(s.Results, Result{ID: string(k), Environment: reg.APNSEnvironment})
				}
				return nil
			}); e != nil {
				return e
			}
		}
		return b.Put(key, []byte("pending"))
	})
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if pending {
		fail(w, 503, "dispatch_outcome_unknown")
		return
	}
	if s.Replay {
		reply(w, 200, s)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
	defer cancel()
	for i, d := range targets {
		result := a.push.send(ctx, d, v, payload)
		result.ID = s.Results[i].ID
		result.Environment = d.APNSEnvironment
		s.Results[i] = result
		if result.Status == "accepted_by_apns" {
			s.Accepted++
		} else {
			s.Failed++
		}
	}
	err = a.db.Update(func(tx *bolt.Tx) error {
		for _, res := range s.Results {
			if res.Status == "unregistered_token" {
				if err := deactivate(tx.Bucket(registrations), res.ID); err != nil {
					return err
				}
			}
		}
		raw, _ := json.Marshal(s)
		return tx.Bucket(alerts).Put(key, raw)
	})
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if len(targets) == 0 {
		reply(w, 200, s)
	} else {
		reply(w, 202, s)
	}
}
func readPush(r *http.Request) ([]byte, error) {
	return io.ReadAll(http.MaxBytesReader(nil, r.Body, 16384))
}
