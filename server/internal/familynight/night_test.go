package familynight

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func enabled() Rules { r := DefaultRules(); r.Enabled = true; return r }
func at(h, m int) time.Time {
	return time.Date(2026, 12, 31, h, m, 0, 0, time.FixedZone("local", 4*3600)).UTC()
}
func ready() State { return State{Night: "2026-12-31", ButtonSent: true} }

func TestWindowAndPoll(t *testing.T) {
	r := enabled()
	var s State
	now := at(22, 30)
	before := now.Add(-1)
	if p := s.Plan(r, before, before); !p.Next.Equal(now) || s.Night != "" || p.SendButton {
		t.Fatal(p)
	}
	p := s.Plan(r, now, time.Time{})
	if !p.SendButton || p.Remind || p.Callback != "bedtime:2026-12-31" || !strings.Contains(p.Text, r.Button) || p.Button != r.Button {
		t.Fatal(p)
	}
	if !s.Plan(r, now, now).SendButton || s.MarkButtonSent("wrong") || !s.MarkButtonSent(p.Night) || s.MarkButtonSent(p.Night) {
		t.Fatal(s)
	}
	for _, poll := range []time.Time{{}, now.Add(-80*time.Second - 1), now.Add(1)} {
		if p := s.Plan(r, now, poll); p.Remind || p.SendButton {
			t.Fatal(p)
		}
	}
	p = s.Plan(r, now, now.Add(-80*time.Second))
	if !p.Remind || !p.Due.Equal(now) || !strings.HasPrefix(p.Text, r.Warnings[0]) || !strings.HasSuffix(p.Text, "0 лари") {
		t.Fatal(p)
	}
	if !s.Complete(r, p, now, false) || s.Complete(r, p, now, true) {
		t.Fatal(s)
	}
	if p = s.Plan(r, now, now); p.Remind || !p.Next.Equal(at(22, 35)) {
		t.Fatal(p)
	}
}

func TestSchedule(t *testing.T) {
	r := enabled()
	for _, c := range []struct {
		now, due, next time.Time
		fine           int
	}{
		{at(23, 0).Add(-1), at(22, 55), at(23, 0), 0},
		{at(23, 0), at(23, 0), at(23, 5), 100},
		{at(24, 0).Add(-1), at(23, 55), at(24, 0), 200},
		{at(24, 0), at(24, 0), at(24, 30), 300},
		{at(24, 30).Add(-1), at(24, 0), at(24, 30), 300},
		{at(24, 30), at(24, 30), at(25, 0), 400},
		{at(28, 0).Add(-1), at(27, 30), at(46, 30), 1000},
	} {
		s := ready()
		p := s.Plan(r, c.now, c.now)
		if !p.Remind || !p.Due.Equal(c.due) || p.FineGEL != c.fine || !s.Complete(r, p, c.now, false) {
			t.Fatal(p)
		}
		if p = s.Plan(r, c.now, c.now); p.Remind || !p.Next.Equal(c.next) {
			t.Fatal(p)
		}
	}
	s := ready()
	if p := s.Plan(r, at(28, 0), at(28, 0)); p.Remind || p.SendButton || !p.Next.Equal(at(46, 30)) {
		t.Fatal(p)
	}
}

func TestSnooze(t *testing.T) {
	r := enabled()
	for _, now := range []time.Time{at(22, 30), at(23, 56), at(27, 55), at(27, 59)} {
		s := ready()
		p := s.Plan(r, now, now)
		done := now.Add(10 * time.Second)
		until := done.Add(5 * time.Minute)
		if !s.Complete(r, p, done, true) || !s.SnoozedUntil.Equal(until) {
			t.Fatal(s)
		}
		p = s.Plan(r, done, done)
		if p.Remind {
			t.Fatal(p)
		}
		if !until.Before(at(28, 0)) {
			if !p.Next.Equal(at(46, 30)) || s.Plan(r, until, until).Remind {
				t.Fatal(p)
			}
			if !s.Plan(r, at(46, 30), at(46, 30)).SendButton || !s.SnoozedUntil.IsZero() {
				t.Fatal(s)
			}
			continue
		}
		if !p.Next.Equal(until) || s.Plan(r, until.Add(-1), until.Add(-1)).Remind {
			t.Fatal(p)
		}
		late := until.Add(time.Hour)
		p = s.Plan(r, late, late)
		if !p.Remind || !p.Due.Equal(until) || !s.Complete(r, p, late, false) || !s.SnoozedUntil.IsZero() || s.Plan(r, late, late).Remind {
			t.Fatal(s)
		}
	}
}

func TestCallbackAndLateCompletion(t *testing.T) {
	r := enabled()
	s := ready()
	cb := CallbackPrefix + s.Night
	for _, now := range []time.Time{at(22, 29), at(28, 0), at(46, 30)} {
		if c := s.Confirm(r, now, cb); c.Accepted || c.Text == "" || s != ready() {
			t.Fatal(c)
		}
	}
	now := at(23, 0)
	if s.Confirm(r, now, cb+"x").Accepted {
		t.Fatal(s)
	}
	p := s.Plan(r, now, now)
	changed := enabled()
	changed.AfterMidnightMinutes++
	if s.Complete(changed, p, now, false) || s.Complete(r, p, at(28, 0), false) {
		t.Fatal(s)
	}
	r.Warnings[0] = "different"
	if s.Complete(r, p, now, false) {
		t.Fatal(s)
	}
	r = enabled()
	c := s.Confirm(r, now, cb)
	if !c.Accepted || c.Duplicate || c.FineGEL != 100 || s.Complete(r, p, now, true) {
		t.Fatal(c)
	}
	again := s.Confirm(r, at(25, 0), cb)
	if !again.Duplicate || !again.Accepted || again.Text != c.Text || !s.ArrivedAt.Equal(now) {
		t.Fatal(again)
	}
	if p = s.Plan(r, now, now); p.Remind || !p.Next.Equal(at(46, 30)) {
		t.Fatal(p)
	}
}

func TestSkip(t *testing.T) {
	r := enabled()
	for _, now := range []time.Time{at(4, 0), at(19, 0), at(22, 30), at(27, 59)} {
		var s State
		if !s.Skip(r, now) || s.Skip(r, now) || s.Night != ready().Night {
			t.Fatal(s)
		}
		if p := s.Plan(r, now, now); p.Remind || p.SendButton || !p.Next.Equal(at(46, 30)) {
			t.Fatal(p)
		}
		if s.Confirm(r, at(27, 59), CallbackPrefix+s.Night).Accepted {
			t.Fatal(s)
		}
		if p := s.Plan(r, at(46, 30), now); !p.SendButton || p.Night != "2027-01-01" || s.Skipped {
			t.Fatal(p)
		}
	}
}

func TestLegacyImport(t *testing.T) {
	var s State
	if err := json.Unmarshal([]byte(`{"night":"2026-12-31","button_sent":true,"arrived_at":"0001-01-01T00:00:00Z","last_reminder":"2026-12-31T23:55:00+04:00","snoozed_until":"2027-01-01T00:00:10+04:00"}`), &s); err != nil {
		t.Fatal(err)
	}
	now := at(24, 0)
	if p := s.Plan(enabled(), now, now); p.SendButton || p.Remind || !p.Next.Equal(now.Add(10*time.Second)) || !s.LastReminder.Equal(at(23, 55)) {
		t.Fatal(p)
	}
}

func TestCustomRules(t *testing.T) {
	r := enabled()
	r.Start = "23:40"
	r.Cutoff = "01:10"
	r.BeforeMidnightMinutes = 7
	r.AfterMidnightMinutes = 45
	r.FineIntervalMinutes = 10
	r.FineGEL = 7
	r.Warnings = []string{"score {fine}"}
	s := ready()
	now := at(23, 59)
	p := s.Plan(r, now, now)
	if p.Text != "score 7" || !p.Due.Equal(at(23, 54)) || !s.Complete(r, p, now, false) || !s.Plan(r, now, now).Next.Equal(at(24, 0)) {
		t.Fatal(p)
	}
	now = at(24, 45)
	p = s.Plan(r, now, now)
	if p.Text != "score 42" || !p.Due.Equal(now) || !s.Complete(r, p, now, false) || !s.Plan(r, now, now).Next.Equal(at(47, 40)) {
		t.Fatal(p)
	}
}

func TestValidation(t *testing.T) {
	r := DefaultRules()
	s := ready()
	now := at(23, 0)
	if r.Enabled || r.Validate() != nil || !s.Plan(r, now, now).Next.IsZero() || s.Skip(r, now) || s.Confirm(r, now, CallbackPrefix+s.Night).Accepted {
		t.Fatal(r)
	}
	for _, bad := range []string{`{"start":"24:00"}`, `{"start":"09:00"}`, `{"cutoff":"4:00"}`, `{"cutoff":"13:00"}`, `{"after_midnight_minutes":0}`, `{"before_midnight_minutes":721}`, `{"fine_interval_minutes":-1}`, `{"fine_gel":-1}`, `{"fine_gel":10001}`, `{"button":" "}`, `{"text":""}`, `{"warnings":[]}`, `{"warnings":[""]}`} {
		r := enabled()
		if err := json.Unmarshal([]byte(bad), &r); err != nil {
			t.Fatal(err)
		}
		if r.Validate() == nil || s.Plan(r, now, now).Remind {
			t.Fatal(bad)
		}
	}
}

func TestCompletionAfterStateReload(t *testing.T) {
	r := enabled()
	s := ready()
	now := at(22, 30)
	if !s.Complete(r, s.Plan(r, now, now), now, false) {
		t.Fatal(s)
	}
	now = at(22, 35)
	p := s.Plan(r, now, now)
	data, err := json.Marshal(s)
	if err != nil {
		t.Fatal(err)
	}
	var loaded State
	if err = json.Unmarshal(data, &loaded); err != nil {
		t.Fatal(err)
	}
	if !loaded.Complete(r, p, now, false) {
		t.Fatal(loaded)
	}
}

func TestPlayfulFine(t *testing.T) {
	r, s, now := enabled(), ready(), at(23, 0)
	if p := s.Plan(r, now, now); !strings.HasSuffix(p.Text, "\nШуточный штраф: 100 лари") {
		t.Fatal(p.Text)
	}
	if c := s.Confirm(r, now, CallbackPrefix+s.Night); c.Text != "Спасибо! На сегодня всё 🌙 Шуточный штраф: 100 лари." {
		t.Fatal(c.Text)
	}
}

func TestExpandedWarning(t *testing.T) {
	r := enabled()
	for _, bad := range []string{"a\rb", "a\tb", "a\u0085b", "a\u200bb", "a\u202eb", "a\xffb", strings.Repeat("я", 512)} {
		r.Warnings = []string{bad}
		if r.Validate() == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	for _, suffix := range []string{"", "{fine}/{fine}"} {
		// Default fine reaches 1000 GEL just before cutoff.
		pad := 1024 - len(renderWarning(suffix, 1000)) - len("🌙\n")
		w := "🌙\n" + strings.Repeat("я", pad/2) + strings.Repeat("x", pad%2) + suffix
		r.Warnings = []string{w}
		if err := r.Validate(); err != nil {
			t.Fatal(err)
		}
		s, now := ready(), at(27, 59)
		if p := s.Plan(r, now, now); len(p.Text) != 1024 {
			t.Fatalf("got %d bytes", len(p.Text))
		}
		r.Warnings[0] += "x"
		if r.Validate() == nil {
			t.Fatal("accepted 1025 bytes")
		}
	}
}
