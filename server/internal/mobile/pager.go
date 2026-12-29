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
var pageIndex = []byte("mobile.pages.byID")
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
	Deadline           time.Time // Sender TTL from creation, before the pending alarm cap.
	Next, Milestone    time.Time
	Slow               bool
	InitialPending     bool
}

func (s PageStatus) open() bool { return s.State == "pending" || s.State == "seen" }

func (s *PageStatus) normalize() {
	switch s.State {
	case "active":
		s.State = "pending"
	case "acknowledged":
		s.State = "seen"
	}
}

func (j pageJob) escalating() bool { return j.State != "seen" && j.Level != "W" && !j.Busy }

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
			s.normalize()
		}
	}
	return
}

// Alerts sent before the pager had no page ID or expiration timestamp.
var legacyAlerts = []byte("mobile.alerts")
var legacyPending = errors.New("legacy dispatch outcome unknown")

func legacyReceipt(tx *bolt.Tx, id string) (PageStatus, error) {
	var summary Summary
	var status PageStatus
	b := tx.Bucket(legacyAlerts)
	if b == nil {
		return status, nil
	}
	raw := b.Get([]byte(id))
	if raw == nil {
		return status, nil
	}
	if string(raw) == "pending" {
		return status, legacyPending
	}
	if err := json.Unmarshal(raw, &summary); err != nil {
		return status, err
	}
	status = PageStatus{ID: id, Level: "W", State: "legacy", Accepted: summary.Accepted, Failed: summary.Failed}
	if len(summary.Results) > 0 || summary.Accepted+summary.Failed > 0 {
		status.Attempts = 1
	}
	return status, nil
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
	j.normalize()
	if j.open() {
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
	key := s.ID
	if !s.open() {
		key += "\x00" + s.Level
		if err := pagePut(tx, pageStatuses, key, s); err != nil {
			return err
		}
	}
	if err := pagePut(tx, pageStatuses, s.ID, s); err != nil {
		return err
	}
	if index := tx.Bucket(pageIndex); index != nil {
		return index.Put([]byte(s.PageID), []byte(key))
	}
	return nil
}

// Index old receipts once. A legacy acknowledgment removed the job and
// discarded its bot ID. Restore only the current attempt, with no send work.
func ensurePageIndex(tx *bolt.Tx, now time.Time) (*bolt.Bucket, error) {
	if b := tx.Bucket(pageIndex); b != nil {
		return b, nil
	}
	index, err := tx.CreateBucket(pageIndex)
	if err != nil {
		return nil, err
	}
	receipts := tx.Bucket(pageStatuses)
	if receipts == nil {
		return index, nil
	}
	var elapsed, superseded []PageStatus
	err = receipts.ForEach(func(k, raw []byte) error {
		var s PageStatus
		if err := json.Unmarshal(raw, &s); err != nil {
			return err
		}
		if s.PageID == "" {
			return nil
		}
		if s.State == "acknowledged" && string(k) != s.ID {
			current, err := loadStatus(tx, s.ID)
			if err != nil {
				return err
			}
			if current.PageID != s.PageID {
				superseded = append(superseded, s)
			}
		} else if s.State == "acknowledged" {
			if !now.Before(s.Until) {
				elapsed = append(elapsed, s)
				return nil
			}
			s.normalize()
			if err := pagePut(tx, activePages, s.ID, pageJob{PageStatus: s}); err != nil {
				return err
			}
		}
		return index.Put([]byte(s.PageID), k)
	})
	if err != nil {
		return nil, err
	}
	// Rewrite receipts after iteration, without historical callbacks.
	// A superseded attempt must never overwrite the current alert.
	for _, s := range superseded {
		s.State = "canceled"
		if err := pagePut(tx, pageStatuses, s.ID+"\x00"+s.Level, s); err != nil {
			return nil, err
		}
	}
	for _, s := range elapsed {
		s.State = "expired"
		if err := saveStatus(tx, s); err != nil {
			return nil, err
		}
	}
	return index, nil
}

func (j *pageJob) finish(tx *bolt.Tx, state, reason string, at time.Time) error {
	if state == "seen" && j.Deadline.After(j.Until) {
		j.Until = j.Deadline
	}
	j.State = state
	j.InitialPending = false
	j.Next, j.Milestone = time.Time{}, time.Time{}
	j.Title, j.Body = "", ""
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
	if _, err := ensurePageIndex(tx, now); err != nil {
		return nil, err
	}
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
		j.normalize()
		jobs = append(jobs, j)
		return nil
	}); err != nil {
		return nil, err
	}
	active := jobs[:0]
	for _, j := range jobs {
		if err := j.applyDeadlines(tx, now); err != nil {
			return nil, err
		}
		if j.open() {
			active = append(active, j)
		}
	}
	return active, nil
}

func (j *pageJob) applyDeadlines(tx *bolt.Tx, now time.Time) error {
	if !j.Milestone.IsZero() && !now.Before(j.Milestone) {
		if err := enqueuePageEvent(tx, "e1_15m_unanswered", j.ID, j.PageID, j.Level, j.BotID, "", j.Milestone); err != nil {
			return err
		}
		j.Milestone = time.Time{}
		j.Slow = true
		if err := j.save(tx); err != nil {
			return err
		}
	}
	if !now.Before(j.Until) {
		return j.finish(tx, "expired", "", j.Until)
	}
	return nil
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

func (a *API) page(w http.ResponseWriter, r *http.Request) {
	if !a.sender(w, r) {
		return
	}
	var v struct {
		Alert
		Severity string `json:"level"`
	}
	raw, err := readPush(r)
	if err != nil || json.Unmarshal(raw, &v) != nil || !nonempty(v.AlertID, v.Title, v.Body) || a.routes[v.BotID] == "" || len(v.AlertID) > 64 || strings.ContainsAny(v.AlertID, "\r\n\x00") || v.TTL < 1 || v.TTL > 86400 {
		fail(w, 422, "invalid_page")
		return
	}
	level := v.Severity
	if level == "" {
		level = "W"
	}
	if level != "W" && (level != "E1" && level != "E2" || v.TTL < 300) {
		fail(w, 422, "invalid_page")
		return
	}
	var id [16]byte
	rand.Read(id[:])
	j := pageJob{PageStatus: PageStatus{ID: v.AlertID, PageID: hex.EncodeToString(id[:]), Level: level, State: "pending"}, BotID: v.BotID, Title: level + ": " + v.Title, Body: v.Body}
	type stop struct {
		job    pageJob
		reason string
	}
	var stopped []stop
	downgrade := false
	replay := false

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
			status, err = legacyReceipt(tx, j.ID)
			if err != nil {
				return err
			}
			if status.ID != "" {
				j.PageStatus = status
				replay = true
				return nil
			}
		}
		if old.open() && (old.Level == "E1" || old.Level == "E2" && level == "W") {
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
		j.Deadline = now.Add(time.Duration(v.TTL) * time.Second)
		j.Until = j.Deadline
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
	if !replay {
		a.signalWake()
		// Once committed, finish bounded delivery even if the sender
		// disconnects. A replay will only read the saved status.
		for _, old := range stopped {
			_, _ = a.dispatchPage(context.WithoutCancel(r.Context()), &old.job, false, old.reason)
		}
		_, err = a.dispatchPage(context.WithoutCancel(r.Context()), &j, false, "")
		if err != nil {
			fail(w, 500, "storage_error")
			return
		}
		if j.Attempts > 0 {
			code = 202
		}
	}
	reply(w, code, j.PageStatus)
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
			s, err = legacyReceipt(tx, v.AlertID)
		}
		if err != nil || !cancel || !s.open() || v.PageID != s.PageID {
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
	_, err = a.recordResponse(v.WakeID, "seen")
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	w.WriteHeader(204)
}

func (a *API) respondPage(w http.ResponseWriter, r *http.Request) {
	if a.authenticate(w, r) == "" {
		return
	}
	var v struct{ PageID, State string }
	raw, err := readPush(r)
	if err != nil || json.Unmarshal(raw, &v) != nil || !pageIDPattern.MatchString(v.PageID) || (v.State != "accepted" && v.State != "declined") {
		fail(w, 422, "invalid_response")
		return
	}
	state, err := a.recordResponse(v.PageID, v.State)
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if state == "" {
		fail(w, 404, "page_not_found")
		return
	}
	if state != v.State {
		reply(w, 409, map[string]any{
			"pageId": v.PageID, "state": state,
			"error": map[string]string{"code": "page_conflict", "message": "Page is already " + state},
		})
		return
	}
	reply(w, 200, map[string]string{"pageId": v.PageID, "state": state})
}

// Resolve and transition one exact attempt under the same write lock. A
// delayed device response never needs to scan other jobs or past receipts.
func (a *API) recordResponse(id, want string) (string, error) {
	var state string
	err := a.db.Update(func(tx *bolt.Tx) error {
		now := a.now().UTC()
		index, err := ensurePageIndex(tx, now)
		if err != nil {
			return err
		}
		key := index.Get([]byte(id))
		if key == nil {
			return nil
		}
		s, err := loadStatus(tx, string(key))
		if err != nil {
			return err
		}
		if s.PageID != id {
			return errors.New("wrong page receipt")
		}
		state = s.State
		if !s.open() {
			return nil
		}
		// Legacy acknowledged receipts can predate a replacement.
		current, err := loadStatus(tx, s.ID)
		if err != nil {
			return err
		}
		if current.PageID != id {
			state = "canceled"
			return nil
		}
		var j pageJob
		b := tx.Bucket(activePages)
		if b == nil {
			return errors.New("missing page job")
		}
		if err := json.Unmarshal(b.Get([]byte(s.ID)), &j); err != nil {
			return err
		}
		if j.PageID != id {
			return errors.New("wrong page job")
		}
		j.normalize()
		if err := j.applyDeadlines(tx, now); err != nil {
			return err
		}
		state = j.State
		if !j.open() || state == want {
			return nil
		}
		state = want
		return j.finish(tx, want, "", now)
	})
	if err == nil {
		a.signalPageEvents()
		a.signalWake()
	}
	return state, err
}
