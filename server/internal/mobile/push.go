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
	"strconv"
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

func readPush(r *http.Request) ([]byte, error) {
	return io.ReadAll(http.MaxBytesReader(nil, r.Body, 16384))
}

func (j pageJob) payload(now time.Time, loud bool, reason string) []byte {
	alert := map[string]string{"title": j.Title, "body": j.Body}
	aps := map[string]any{"category": "URGENT_BOT_ALERT", "interruption-level": "time-sensitive", "alert": alert}
	obj := map[string]any{"aps": aps, "alertId": j.ID, "botId": j.BotID, "pageId": j.PageID, "level": j.Level, "deepLink": "automationmobile://bot/" + url.PathEscape(j.BotID) + "?alert=" + strings.ReplaceAll(url.QueryEscape(j.ID), "+", "%20")}
	switch {
	case reason != "":
		obj["canceled"] = true
		alert["title"] = j.Level + ": Canceled"
		aps["mutable-content"] = 1
		aps["content-available"] = 1
		alert["body"] = reason
	case loud:
		aps["category"] = "WAKE_UP"
		aps["mutable-content"] = 1
		aps["content-available"] = 1
		obj["wakeId"] = j.PageID
		obj["wakeUntil"] = earlier(j.Until, now.Add(90*time.Second)).Unix()
	default:
		aps["sound"] = "default"
		if j.escalating() && (j.Next.IsZero() || j.Next.Before(j.Until)) {
			alert["subtitle"] = "Alarm rings soon unless you open this"
		}
	}
	raw, _ := json.Marshal(obj)
	// A long reason must never prevent the server from stopping retries.
	for reason != "" && len(raw) > 4096 {
		runes := []rune(reason)
		reason = string(runes[:len(runes)/2])
		alert["body"] = reason + "…"
		raw, _ = json.Marshal(obj)
	}
	return raw
}

var versionWithBuild = regexp.MustCompile(`^[0-9]+(\.[0-9]+)* \(([0-9]+)\)$`)

func supportsPager(version string) bool {
	match := versionWithBuild.FindStringSubmatch(version)
	if match == nil {
		return false
	}
	build, err := strconv.Atoi(match[2])
	return err == nil && build >= 8
}

// The request handler and the scheduler can both find the same pending
// page. Hold push.mu through completion so the loser sees the winner’s counts.
// Commit the reservation immediately before I/O. A crash after this point
// leaves an uncertain outcome, never permission to repeat the gentle push.
func (a *API) reserveInitial(j *pageJob) (bool, error) {
	claimed := false
	err := a.changePages(func(tx *bolt.Tx, jobs []pageJob, now time.Time) error {
		for _, current := range jobs {
			if current.PageID != j.PageID {
				continue
			}
			*j = current
			if !j.InitialPending {
				return nil
			}
			j.InitialPending = false
			if j.escalating() {
				grace := time.Minute
				if j.Level == "E2" {
					grace = 3 * time.Minute
				}
				j.Next = now.Add(grace)
			}
			claimed = true
			return j.save(tx)
		}
		s, err := j.receipt(tx)
		j.PageStatus = s
		return err
	})
	return claimed, err
}

func (a *API) dispatchPage(parent context.Context, j *pageJob, loud bool, reason string) ([]Result, error) {
	a.push.mu.Lock()
	defer a.push.mu.Unlock()
	type target struct {
		id string
		d  registration
	}
	var targets []target
	capable := 0
	err := a.db.View(func(tx *bolt.Tx) error {
		b := tx.Bucket(registrations)
		if b == nil {
			return nil
		}
		return b.ForEach(func(k, raw []byte) error {
			var d registration
			if err := json.Unmarshal(raw, &d); err != nil {
				return err
			}
			if d.DeviceToken != "" {
				if supportsPager(d.AppVersion) {
					capable++
				} else if loud || reason != "" {
					return nil
				}
				targets = append(targets, target{string(k), d})
			}
			return nil
		})
	})
	if err != nil {
		return nil, err
	}
	if reason != "" {
		// The request and recovery worker race under push.mu. Only one sends.
		var pending bool
		if err := a.db.View(func(tx *bolt.Tx) error {
			b := tx.Bucket(pendingStops)
			pending = b != nil && b.Get([]byte(j.PageID)) != nil
			return nil
		}); err != nil || !pending {
			return nil, err
		}
	}
	if !loud && reason == "" {
		if err := parent.Err(); err != nil {
			return nil, err
		}
		claimed, err := a.reserveInitial(j)
		if err != nil || !claimed {
			return []Result{}, err
		}
	}
	ctx, cancel := context.WithTimeout(parent, 10*time.Second)
	defer cancel()
	results := []Result{}
	for _, t := range targets {
		if ctx.Err() != nil || a.push.send == nil {
			break
		}
		// Ack and cancel commit independently of slow APNs calls. Recheck
		// after acquiring push.mu and between devices.
		if reason == "" {
			var s PageStatus
			if err := a.db.View(func(tx *bolt.Tx) error {
				var err error
				s, err = loadStatus(tx, j.ID)
				return err
			}); err != nil {
				return nil, err
			}
			if s.PageID != j.PageID || s.State != "active" {
				break
			}
		}
		now := a.now().UTC()
		ttl := int((j.Until.Sub(now) + time.Second - 1) / time.Second)
		if loud {
			ttl = min(40, ttl)
		}
		if reason != "" {
			ttl = 90
		}
		if ttl < 1 {
			break
		}
		v := Alert{AlertID: j.PageID, TTL: ttl}
		display := *j
		if !supportsPager(t.d.AppVersion) {
			display.Busy = true
		}
		res := a.push.send(ctx, t.d, v, display.payload(now, loud, reason))
		res.ID = t.id
		res.Environment = t.d.APNSEnvironment
		results = append(results, res)
	}
	err = a.db.Update(func(tx *bolt.Tx) error {
		s, err := j.receipt(tx)
		if err != nil {
			return err
		}
		for resIndex, res := range results {
			if res.Status == "unregistered_token" {
				if supportsPager(targets[resIndex].d.AppVersion) {
					capable--
				}
				if err := deactivate(tx.Bucket(registrations), res.ID); err != nil {
					return err
				}
			}
			if res.Status == "accepted_by_apns" {
				s.Accepted++
			} else {
				s.Failed++
			}
		}
		if reason != "" {
			if ctx.Err() != nil && len(results) < len(targets) {
				return ctx.Err()
			}
			return tx.Bucket(pendingStops).Delete([]byte(j.PageID))
		}
		s.NoCapableDevice = s.Level != "W" && capable == 0
		if len(results) > 0 {
			s.Attempts++
		}
		j.PageStatus = s
		if s.State == "active" {
			var current pageJob
			if err := json.Unmarshal(tx.Bucket(activePages).Get([]byte(j.ID)), &current); err != nil {
				return err
			}
			current.PageStatus = s
			return current.save(tx)
		}
		latest, err := loadStatus(tx, j.ID)
		if err != nil {
			return err
		}
		if latest.PageID != s.PageID {
			return pagePut(tx, pageStatuses, s.ID+"\x00"+s.Level, s)
		}
		return saveStatus(tx, s)
	})
	return results, err
}
