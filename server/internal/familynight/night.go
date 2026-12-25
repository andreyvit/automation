// Package familynight plans bedtime messages. The caller serializes events,
// persists State and performs delivery. All event times come from the caller.
package familynight

import (
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const CallbackPrefix = "bedtime:"

var tbilisi = func() *time.Location {
	loc, err := time.LoadLocation("Asia/Tbilisi")
	if err != nil {
		panic(err)
	}
	return loc
}()

type Rules struct {
	Enabled               bool     `json:"enabled"`
	Start                 string   `json:"start"`
	Cutoff                string   `json:"cutoff"`
	BeforeMidnightMinutes int      `json:"before_midnight_minutes"`
	AfterMidnightMinutes  int      `json:"after_midnight_minutes"`
	FineIntervalMinutes   int      `json:"fine_interval_minutes"`
	FineGEL               int      `json:"fine_gel"` // A joke displayed in messages only.
	Text                  string   `json:"text"`
	Button                string   `json:"button"`
	Warnings              []string `json:"warnings"`
}

// DefaultRules supplies disabled examples for tests. Real rules come from private configuration.
func DefaultRules() Rules {
	return Rules{
		Start: "22:30", Cutoff: "04:00", BeforeMidnightMinutes: 5, AfterMidnightMinutes: 30,
		FineIntervalMinutes: 30, FineGEL: 100,
		Text:     "Select {button} to confirm arrival.",
		Button:   "Arrived",
		Warnings: []string{"Moonrise!", "Pillow patrol!", "Last call for dreams!"},
	}
}

func validText(s string, limit int) bool {
	return utf8.ValidString(s) && !strings.ContainsFunc(s, func(r rune) bool {
		return r != '\n' && (unicode.IsControl(r) || unicode.Is(unicode.Cf, r))
	}) && strings.TrimSpace(s) != "" && utf8.RuneCountInString(s) <= limit
}

func clock(s string) (time.Duration, error) {
	t, err := time.Parse("15:04", s)
	if err != nil || len(s) != 5 {
		return 0, errors.New("expected HH:MM")
	}
	return time.Duration(t.Hour()*60+t.Minute()) * time.Minute, nil
}

func (r Rules) Validate() error {
	start, err := clock(r.Start)
	if err != nil || start < 12*time.Hour {
		return errors.New("start must be 12:00–23:59")
	}
	end, err := clock(r.Cutoff)
	if err != nil || end >= 12*time.Hour {
		return errors.New("cutoff must be 00:00–11:59")
	}
	for _, n := range []int{r.BeforeMidnightMinutes, r.AfterMidnightMinutes, r.FineIntervalMinutes} {
		if n < 1 || n > 720 {
			return errors.New("intervals must be 1–720 minutes")
		}
	}
	if r.FineGEL < 0 || r.FineGEL > 10000 {
		return errors.New("fine must be 0–10000 GEL")
	}
	if !validText(r.Button, 64) || !validText(r.Text, 2048) || !validText(r.message(), 2048) {
		return errors.New("invalid button or message")
	}
	if len(r.Warnings) < 1 || len(r.Warnings) > 64 {
		return errors.New("expected 1–64 warnings")
	}
	// Check every expansion at the largest fine before the exclusive cutoff.
	lastMinute := int((24*time.Hour-start+end)/time.Minute) - 1
	maxFine := lastMinute / r.FineIntervalMinutes * r.FineGEL
	for _, w := range r.Warnings {
		if !validText(w, 1024) || len(renderWarning(w, maxFine)) > 1024 {
			return errors.New("invalid warning or expanded warning exceeds 1024 bytes")
		}
	}
	return nil
}

func (r Rules) message() string { return strings.ReplaceAll(r.Text, "{button}", r.Button) }

type State struct {
	Night        string    `json:"night"`
	ButtonSent   bool      `json:"button_sent"`
	ArrivedAt    time.Time `json:"arrived_at,omitzero"`
	LastReminder time.Time `json:"last_reminder,omitzero"`
	SnoozedUntil time.Time `json:"snoozed_until,omitzero"`
	Skipped      bool      `json:"skipped,omitempty"`
}

type window struct {
	start, midnight, end time.Time
	night                string
}

// Before cutoff, the night belongs to yesterday. During the day Skip targets
// the upcoming evening, but planning alone leaves last night's record intact.
func (r Rules) window(now time.Time) window {
	now = now.In(tbilisi)
	start, _ := clock(r.Start)
	cutoff, _ := clock(r.Cutoff)
	day := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, tbilisi)
	if now.Before(day.Add(cutoff)) {
		day = day.AddDate(0, 0, -1)
	}
	midnight := day.AddDate(0, 0, 1)
	return window{day.Add(start), midnight, midnight.Add(cutoff), day.Format(time.DateOnly)}
}

func (r Rules) fine(w window, at time.Time) int {
	return max(0, int(at.Sub(w.start)/(time.Duration(r.FineIntervalMinutes)*time.Minute))) * r.FineGEL
}

type Plan struct {
	Night, Text, Button, Callback string
	SendButton, Remind            bool
	Due, Next                     time.Time
	FineGEL                       int
	rules                         Rules
	state                         State
}

// slot returns the latest scheduled slot and the following wake time.
// Midnight always starts a fresh cadence, even for uneven intervals.
func (r Rules) slot(w window, now time.Time) (time.Time, time.Time) {
	anchor, minutes := w.start, r.BeforeMidnightMinutes
	if !now.Before(w.midnight) {
		anchor, minutes = w.midnight, r.AfterMidnightMinutes
	}
	interval := time.Duration(minutes) * time.Minute
	due := anchor.Add(now.Sub(anchor) / interval * interval)
	next := due.Add(interval)
	if now.Before(w.midnight) && next.After(w.midnight) {
		next = w.midnight
	}
	return due, next
}

// Plan rolls the state forward on entry to a new night. Persist before
// delivery. Replan on action completion, poll recovery and settings changes.
// Zero Next means wait for an event. The caller owns failure backoff.
func (s *State) Plan(r Rules, now, lastPoll time.Time) Plan {
	if !r.Enabled || r.Validate() != nil {
		return Plan{}
	}
	w := r.window(now)
	p := Plan{Night: w.night, Next: w.start.AddDate(0, 0, 1)}
	if s.Night == w.night && (s.Skipped || !s.ArrivedAt.IsZero()) {
		if !s.ArrivedAt.IsZero() {
			p.FineGEL = r.fine(w, s.ArrivedAt)
		}
		return p
	}
	if now.Before(w.start) {
		p.Next = w.start
		return p
	}
	if s.Night != w.night {
		*s = State{Night: w.night}
	}
	p.FineGEL = r.fine(w, now)
	if !s.ButtonSent {
		p.SendButton = true
		p.Text, p.Button, p.Callback = r.message(), r.Button, CallbackPrefix+w.night
		p.Next = time.Time{}
		return p
	}
	due, next := r.slot(w, now)
	if s.SnoozedUntil.After(s.LastReminder) {
		due, next = s.SnoozedUntil, s.SnoozedUntil
	}
	if now.Before(due) || !due.After(s.LastReminder) {
		if next.Before(w.end) {
			p.Next = next
		}
		return p
	}
	if lastPoll.IsZero() || lastPoll.After(now) || now.Sub(lastPoll) > 80*time.Second {
		return p
	}
	p.Remind, p.Due, p.Next = true, due, time.Time{}
	// The original rotation always counted five-minute blocks, even after midnight.
	i := int(due.Sub(w.start) / (5 * time.Minute))
	warning := r.Warnings[max(0, i)%len(r.Warnings)]
	p.Text = renderWarning(warning, p.FineGEL)
	p.state, p.rules = *s, r
	p.rules.Warnings = slices.Clone(r.Warnings)
	return p
}

func renderWarning(warning string, fine int) string {
	if !strings.Contains(warning, "{fine}") {
		warning += "\nШуточный штраф: {fine} лари"
	}
	return strings.ReplaceAll(warning, "{fine}", strconv.Itoa(fine))
}

func (s *State) MarkButtonSent(night string) bool {
	if night == "" || night != s.Night || s.ButtonSent || s.Skipped || !s.ArrivedAt.IsZero() {
		return false
	}
	s.ButtonSent = true
	return true
}

// Persistence can change time zone pointers and strip monotonic readings.
func (s State) same(other State) bool {
	return s.Night == other.Night && s.ButtonSent == other.ButtonSent && s.Skipped == other.Skipped &&
		s.ArrivedAt.Equal(other.ArrivedAt) && s.LastReminder.Equal(other.LastReminder) &&
		s.SnoozedUntil.Equal(other.SnoozedUntil)
}

// Complete records a successful dismissal or five-minute snooze. Discard
// results from a helper that outlived its night, state or settings.
func (s *State) Complete(r Rules, p Plan, now time.Time, snoozed bool) bool {
	if !p.Remind || !p.state.same(*s) || !reflect.DeepEqual(r, p.rules) || now.Before(p.Due) {
		return false
	}
	w := r.window(now)
	if w.night != p.Night || now.Before(w.start) {
		return false
	}
	// Consume slots missed while snoozed or while the helper was open.
	slot, _ := r.slot(w, now)
	s.LastReminder = p.Due
	if slot.After(p.Due) {
		s.LastReminder = slot
	}
	s.SnoozedUntil = time.Time{}
	if snoozed {
		s.SnoozedUntil = now.Add(5 * time.Minute)
	}
	return true
}

type Confirmation struct {
	Accepted, Duplicate bool
	FineGEL             int
	Text                string
}

// Confirm requires the caller to verify the sender and private chat first.
// A callback may arrive before the button send acknowledgement.
func (s *State) Confirm(r Rules, now time.Time, callback string) Confirmation {
	stale := Confirmation{Text: "Эта кнопка уже не действует."}
	if !r.Enabled || r.Validate() != nil {
		return stale
	}
	w := r.window(now)
	if now.Before(w.start) || s.Night != w.night || s.Skipped || callback != CallbackPrefix+w.night {
		return stale
	}
	duplicate := !s.ArrivedAt.IsZero()
	if !duplicate {
		s.ArrivedAt = now
		s.SnoozedUntil = time.Time{}
	}
	fine := r.fine(w, s.ArrivedAt)
	return Confirmation{Accepted: true, Duplicate: duplicate, FineGEL: fine, Text: fmt.Sprintf("Спасибо! На сегодня всё 🌙 Шуточный штраф: %d лари.", fine)}
}

func (s *State) Skip(r Rules, now time.Time) bool {
	if !r.Enabled || r.Validate() != nil {
		return false
	}
	night := r.window(now).night
	if s.Night != night {
		*s = State{Night: night}
	}
	if s.Skipped || !s.ArrivedAt.IsZero() {
		return false
	}
	s.Skipped = true
	s.SnoozedUntil = time.Time{}
	return true
}
