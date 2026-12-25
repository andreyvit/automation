package mobile

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const maxHealthReceipts = 512

var receiptFile = regexp.MustCompile(`^[0-9]{19}-[0-9a-f]{32}\.json$`)

// No paths, payloads, tokens or free-form client text in the journal.
type healthReceipt struct {
	Received time.Time `json:"received"`
	Build    uint32    `json:"build"`
	SyncID   string    `json:"syncId"`
	Trigger  string    `json:"trigger"`
	State    string    `json:"state"`
	Outcome  string    `json:"outcome"`
}

func parseHealthReceipt(h http.Header, at time.Time) (healthReceipt, bool) {
	values := h.Values("X-Health-Sync")
	if len(values) != 1 || len(values[0]) > 96 {
		return healthReceipt{}, false
	}
	parts := strings.Split(values[0], ":")
	if len(parts) != 4 || !uuid.MatchString(parts[1]) {
		return healthReceipt{}, false
	}
	build, err := strconv.ParseUint(parts[0], 10, 32)
	if err != nil || build == 0 || (parts[3] != "background" && parts[3] != "foreground") {
		return healthReceipt{}, false
	}
	switch parts[2] {
	case "launch", "hk_observer", "bg_refresh", "foreground", "manual_settings", "onboarding_complete", "protected_data_unlocked", "follow_up", "other":
		return healthReceipt{Received: at.UTC(), Build: uint32(build), SyncID: strings.ToLower(parts[1]), Trigger: parts[2], State: parts[3]}, true
	}
	return healthReceipt{}, false
}

// Only one expiry timer per installation. Restart restores timers even if
// the phone never uploads again. The journal is independent of day storage.
type healthJournal struct {
	root   string
	mu     sync.Mutex
	timers map[string]*time.Timer
}

func newHealthJournal(root string) *healthJournal {
	j := &healthJournal{root: root, timers: make(map[string]*time.Timer)}
	dirs, _ := os.ReadDir(root)
	j.mu.Lock()
	defer j.mu.Unlock()
	for _, d := range dirs {
		if d.IsDir() {
			j.prune(filepath.Join(root, d.Name()), time.Now())
		}
	}
	return j
}

func (j *healthJournal) record(id string, receipt healthReceipt) {
	raw, err := json.Marshal(receipt)
	if err != nil {
		return
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	dir := filepath.Join(j.root, id)
	if os.MkdirAll(dir, 0700) != nil {
		return
	}
	name := strconv.FormatInt(receipt.Received.UnixNano(), 10) + "-" + randomID() + ".json"
	// Best effort. Never retry or fail a Health upload for diagnostics.
	_ = os.WriteFile(filepath.Join(dir, name), raw, 0600)
	j.prune(dir, time.Now())
}

// Caller holds mu. ReadDir sorts by receipt time, oldest first.
func (j *healthJournal) prune(dir string, now time.Time) {
	files, err := os.ReadDir(dir)
	var next time.Time
	if err != nil && !os.IsNotExist(err) {
		next = now.Add(time.Minute)
	}
	files = slices.DeleteFunc(files, func(f os.DirEntry) bool {
		return !f.Type().IsRegular() || !receiptFile.MatchString(f.Name())
	})
	for i, f := range files {
		stamp, _, _ := strings.Cut(f.Name(), "-")
		ns, err := strconv.ParseInt(stamp, 10, 64)
		expiry := time.Unix(0, ns).Add(retention)
		if err == nil && expiry.After(now) && len(files)-i <= maxHealthReceipts {
			if next.IsZero() || expiry.Before(next) {
				next = expiry
			}
			break
		}
		if err := os.Remove(filepath.Join(dir, f.Name())); err != nil && !os.IsNotExist(err) {
			next = now.Add(time.Minute)
		}
	}
	if timer := j.timers[dir]; timer != nil {
		timer.Stop()
		delete(j.timers, dir)
	}
	if !next.IsZero() {
		j.timers[dir] = time.AfterFunc(time.Until(next), func() {
			j.mu.Lock()
			defer j.mu.Unlock()
			j.prune(dir, time.Now())
		})
	}
}
