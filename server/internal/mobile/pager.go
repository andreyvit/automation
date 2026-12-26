package mobile

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"strings"
	"time"

	bolt "go.etcd.io/bbolt"
)

// Keep the cancellation reason until dispatch, without the original title or body.
var pendingStops = []byte("mobile.pages.pendingStops")

type pageStop struct {
	Job    pageJob
	Reason string
}

// The old service must finish its wake before the pager takes ownership.
func checkLegacyWake(db *bolt.DB, now time.Time) error {
	return db.View(func(tx *bolt.Tx) error {
		b := tx.Bucket([]byte("wake-v1"))
		if b == nil {
			return nil
		}
		raw := b.Get([]byte{0})
		if raw == nil {
			return nil
		}
		var wake struct{ Until time.Time }
		if json.Unmarshal(raw, &wake) != nil || wake.Until.IsZero() || now.Before(wake.Until) {
			return errors.New("legacy wake active or unreadable: resume previous server and drain before pager upgrade")
		}
		return nil
	})
}

var activePages = []byte("mobile.pages.active")
var pageStatuses = []byte("mobile.pages.status")
var pageIDPattern = regexp.MustCompile("^[0-9a-f]{32}$")
var oversized = errors.New("page payload too large")

type PageStatus struct {
	ID              string    `json:"alertId"`
	PageID          string    `json:"pageId"`
	Level           string    `json:"level"`
	State           string    `json:"state"`
	Busy            bool      `json:"escalationBusy"`
	NoCapableDevice bool      `json:"noCapableDevice"`
	Until           time.Time `json:"expiresAt"`
	Attempts        int       `json:"attempts"`
	Accepted        int       `json:"apnsAcceptances"`
	Failed          int       `json:"failedCount"`
}

type pageJob struct {
	PageStatus
	BotID, Title, Body string
	Next, Milestone    time.Time
	Slow               bool
	InitialPending     bool
}

func (j pageJob) escalating() bool { return j.Level != "W" && !j.Busy }

func pagePut(tx *bolt.Tx, bucket []byte, id string, v any) error {
	b, err := tx.CreateBucketIfNotExists(bucket)
	if err != nil {
		return err
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return b.Put([]byte(id), raw)
}

func loadStatus(tx *bolt.Tx, id string) (s PageStatus, err error) {
	if b := tx.Bucket(pageStatuses); b != nil {
		if raw := b.Get([]byte(id)); raw != nil {
			err = json.Unmarshal(raw, &s)
		}
	}
	return
}

// Alerts sent before the pager had no page ID or expiration timestamp.
var legacyAlerts = []byte("mobile.alerts")
var legacyPending = errors.New("legacy dispatch outcome unknown")

func legacyReceipt(tx *bolt.Tx, id string) (Summary, PageStatus, error) {
	var summary Summary
	var status PageStatus
	b := tx.Bucket(legacyAlerts)
	if b == nil {
		return summary, status, nil
	}
	raw := b.Get([]byte(id))
	if raw == nil {
		return summary, status, nil
	}
	if string(raw) == "pending" {
		return summary, status, legacyPending
	}
	if err := json.Unmarshal(raw, &summary); err != nil {
		return summary, status, err
	}
	summary.Replay = true
	status = PageStatus{ID: id, Level: "W", State: "legacy", Accepted: summary.Accepted, Failed: summary.Failed}
	if len(summary.Results) > 0 || summary.Accepted+summary.Failed > 0 {
		status.Attempts = 1
	}
	return summary, status, nil
}

// A level change can finish this attempt while its HTTP request is in flight.
func (j pageJob) receipt(tx *bolt.Tx) (PageStatus, error) {
	s, err := loadStatus(tx, j.ID)
	if err == nil && s.PageID != j.PageID {
		s, err = loadStatus(tx, j.ID+"\x00"+j.Level)
	}
	if err == nil && s.PageID != j.PageID {
		return s, errors.New("missing page receipt")
	}
	return s, err
}

func (j pageJob) save(tx *bolt.Tx) error {
	if j.State == "active" {
		if err := pagePut(tx, activePages, j.ID, j); err != nil {
			return err
		}
	} else if err := tx.Bucket(activePages).Delete([]byte(j.ID)); err != nil {
		return err
	}
	return saveStatus(tx, j.PageStatus)
}

// Alert IDs cannot contain NUL. Keep a terminal receipt per level so a
// delayed retry cannot undo a later cancellation and level change.
func saveStatus(tx *bolt.Tx, s PageStatus) error {
	if s.State != "active" {
		if err := pagePut(tx, pageStatuses, s.ID+"\x00"+s.Level, s); err != nil {
			return err
		}
	}
	return pagePut(tx, pageStatuses, s.ID, s)
}

func (j *pageJob) finish(tx *bolt.Tx, state, reason string, at time.Time) error {
	j.State = state
	if err := j.save(tx); err != nil {
		return err
	}
	if state == "canceled" {
		stop := pageStop{Job: pageJob{PageStatus: j.PageStatus, BotID: j.BotID}, Reason: reason}
		if err := pagePut(tx, pendingStops, j.PageID, stop); err != nil {
			return err
		}
	}
	return enqueuePageEvent(tx, state, j.ID, j.PageID, j.Level, j.BotID, reason, at)
}

// Apply elapsed deadlines before any command, including after a restart.
// Collect before mutating Bolt buckets so deletes cannot skip adjacent keys.
func currentPages(tx *bolt.Tx, now time.Time) ([]pageJob, error) {
	b := tx.Bucket(activePages)
	if b == nil {
		return nil, nil
	}
	var jobs []pageJob
	if err := b.ForEach(func(_, raw []byte) error {
		var j pageJob
		if err := json.Unmarshal(raw, &j); err != nil {
			return err
		}
		jobs = append(jobs, j)
		return nil
	}); err != nil {
		return nil, err
	}
	active := jobs[:0]
	for _, j := range jobs {
		if !j.Milestone.IsZero() && !now.Before(j.Milestone) {
			if err := enqueuePageEvent(tx, "e1_15m_unanswered", j.ID, j.PageID, j.Level, j.BotID, "", j.Milestone); err != nil {
				return nil, err
			}
			j.Milestone = time.Time{}
			j.Slow = true
			if err := j.save(tx); err != nil {
				return nil, err
			}
		}
		if !now.Before(j.Until) {
			if err := j.finish(tx, "expired", "", j.Until); err != nil {
				return nil, err
			}
		} else {
			active = append(active, j)
		}
	}
	return active, nil
}

func (a *API) changePages(fn func(*bolt.Tx, []pageJob, time.Time) error) error {
	err := a.db.Update(func(tx *bolt.Tx) error {
		now := a.now().UTC()
		jobs, err := currentPages(tx, now)
		if err != nil {
			return err
		}
		return fn(tx, jobs, now)
	})
	if err == nil {
		a.signalPageEvents()
	}
	return err
}

func (a *API) sender(w http.ResponseWriter, r *http.Request) bool {
	if a.isSender(r) {
		return true
	}
	if a.authenticate(w, r) != "" {
		fail(w, 403, "forbidden")
	}
	return false
}

func (a *API) alert(w http.ResponseWriter, r *http.Request) { a.startPage(w, r, true) }

func (a *API) page(w http.ResponseWriter, r *http.Request) { a.startPage(w, r, false) }

func (a *API) startPage(w http.ResponseWriter, r *http.Request, legacy bool) {
	if !a.sender(w, r) {
		return
	}
	var v struct {
		Alert
		Severity string `json:"level"`
	}
	raw, err := readPush(r)
	if err != nil || json.Unmarshal(raw, &v) != nil || !nonempty(v.AlertID, v.Title, v.Body) || a.routes[v.BotID] == "" || len(v.AlertID) > 64 || strings.ContainsAny(v.AlertID, "\r\n\x00") || v.TTL < 1 || v.TTL > 86400 || legacy && v.Level != "time-sensitive" {
		fail(w, 422, "invalid_page")
		return
	}
	level := v.Severity
	if legacy || level == "" {
		level = "W"
	}
	if level != "W" && (level != "E1" && level != "E2" || v.TTL < 300) {
		fail(w, 422, "invalid_page")
		return
	}
	var id [16]byte
	rand.Read(id[:])
	j := pageJob{PageStatus: PageStatus{ID: v.AlertID, PageID: hex.EncodeToString(id[:]), Level: level, State: "active"}, BotID: v.BotID, Title: level + ": " + v.Title, Body: v.Body}
	type stop struct {
		job    pageJob
		reason string
	}
	var stopped []stop
	downgrade := false
	replay := false
	var prior Summary

	err = a.changePages(func(tx *bolt.Tx, jobs []pageJob, now time.Time) error {
		old, err := loadStatus(tx, j.ID)
		if err != nil {
			return err
		}
		if old.Level == level {
			j.PageStatus = old
			replay = true
			return nil
		}
		receipt, err := loadStatus(tx, j.ID+"\x00"+level)
		if err != nil {
			return err
		}
		if receipt.ID != "" {
			j.PageStatus = receipt
			replay = true
			return nil
		}
		if level == "W" {
			var status PageStatus
			prior, status, err = legacyReceipt(tx, j.ID)
			if err != nil {
				return err
			}
			if status.ID != "" {
				j.PageStatus = status
				replay = true
				return nil
			}
		}
		if old.State == "active" && (old.Level == "E1" || old.Level == "E2" && level == "W") {
			downgrade = true
			return nil
		}
		for _, other := range jobs {
			if other.ID == j.ID || other.escalating() && level == "E1" && other.Level == "E2" {
				reason := "Replaced by " + level
				if other.ID != j.ID {
					reason = "Alarm stopped for another E1. Still needs attention."
				}
				if err := other.finish(tx, "canceled", reason, now); err != nil {
					return err
				}
				stopped = append(stopped, stop{other, reason})
			} else if level != "W" && other.escalating() {
				j.Busy = true
			}
		}
		j.InitialPending = true
		j.Until = now.Add(time.Duration(v.TTL) * time.Second)
		switch level {
		case "E1":
			j.Until = earlier(j.Until, now.Add(time.Hour))
			if m := now.Add(15 * time.Minute); m.Before(j.Until) {
				j.Milestone = m
			}
		case "E2":
			j.Until = earlier(j.Until, now.Add(15*time.Minute))
		}
		if len(j.payload(now, false, "")) > 4096 || j.escalating() && len(j.payload(now, true, "")) > 4096 {
			return oversized
		}
		return j.save(tx)
	})
	if errors.Is(err, legacyPending) {
		fail(w, 503, "dispatch_outcome_unknown")
		return
	}
	if errors.Is(err, oversized) {
		fail(w, 422, "oversize")
		return
	}
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if downgrade {
		fail(w, 409, "active_page_cancel_first")
		return
	}
	code := 200
	results := []Result{}
	if !replay {
		a.signalWake()
		// Once committed, finish bounded delivery even if the sender
		// disconnects. A replay will only read the saved status.
		for _, old := range stopped {
			_, _ = a.dispatchPage(context.WithoutCancel(r.Context()), &old.job, false, old.reason)
		}
		results, err = a.dispatchPage(context.WithoutCancel(r.Context()), &j, false, "")
		if err != nil {
			fail(w, 500, "storage_error")
			return
		}
		if j.Attempts > 0 {
			code = 202
		}
	}
	if legacy && prior.Replay {
		reply(w, 200, prior)
	} else if legacy {
		reply(w, code, Summary{ID: j.ID, Replay: replay, Accepted: j.Accepted, Failed: j.Failed, Note: "apns_accepted_not_delivery_confirmed", Results: results})
	} else {
		reply(w, code, j.PageStatus)
	}
}

func (a *API) pageStatus(w http.ResponseWriter, r *http.Request) { a.lookupPage(w, r, false) }

func (a *API) cancelPage(w http.ResponseWriter, r *http.Request) { a.lookupPage(w, r, true) }

func (a *API) lookupPage(w http.ResponseWriter, r *http.Request, cancel bool) {
	if !a.sender(w, r) {
		return
	}
	var v struct{ AlertID, PageID, Reason string }
	raw, err := readPush(r)
	if err != nil || json.Unmarshal(raw, &v) != nil || !nonempty(v.AlertID) || strings.ContainsRune(v.AlertID, 0) || cancel && (!nonempty(v.Reason) || !pageIDPattern.MatchString(v.PageID)) {
		fail(w, 422, "invalid_page")
		return
	}
	var s PageStatus
	var stopped pageJob
	err = a.changePages(func(tx *bolt.Tx, jobs []pageJob, now time.Time) error {
		var err error
		s, err = loadStatus(tx, v.AlertID)
		if err == nil && s.ID == "" {
			_, s, err = legacyReceipt(tx, v.AlertID)
		}
		if err != nil || !cancel || s.State != "active" || v.PageID != s.PageID {
			return err
		}
		for _, j := range jobs {
			if j.ID == s.ID {
				if err := j.finish(tx, "canceled", v.Reason, now); err != nil {
					return err
				}
				stopped = j
				s = j.PageStatus
				break
			}
		}
		return nil
	})
	if errors.Is(err, legacyPending) {
		fail(w, 503, "dispatch_outcome_unknown")
		return
	}
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if s.ID == "" {
		fail(w, 404, "page_not_found")
		return
	}
	if cancel && v.PageID != s.PageID {
		fail(w, 409, "page_id_mismatch")
		return
	}
	if stopped.ID != "" {
		a.signalWake()
		_, _ = a.dispatchPage(context.WithoutCancel(r.Context()), &stopped, false, v.Reason)
	}
	reply(w, 200, s)
}

func (a *API) ackWake(w http.ResponseWriter, r *http.Request) {
	if a.authenticate(w, r) == "" {
		return
	}
	var v struct{ WakeID string }
	raw, err := readPush(r)
	if err != nil || json.Unmarshal(raw, &v) != nil || !pageIDPattern.MatchString(v.WakeID) {
		fail(w, 422, "invalid_ack")
		return
	}
	err = a.changePages(func(tx *bolt.Tx, jobs []pageJob, now time.Time) error {
		for _, j := range jobs {
			if j.PageID == v.WakeID {
				return j.finish(tx, "acknowledged", "", now)
			}
		}
		return nil
	})
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	a.signalWake()
	w.WriteHeader(204)
}
