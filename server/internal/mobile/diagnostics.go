package mobile

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Separate files let expiry unlink text without leaving copies in free DB pages.
type diagnostic struct {
	At, Start                            time.Time
	Bot, MessageHash, RunID, Stage, Text string
	LatencyMS                            int64
}

const retention = 72 * time.Hour

var sensitive = regexp.MustCompile(`(?i)(?:data:image\S*|[a-z0-9_+/=-]{32,}|(?:bearer|password|passcode|secret|token|api[_ -]?key|пароль|ключ|код подтверждения|authorization|otp|pin code|verification code)(?s:.*)|-----BEGIN .*|sk[-_]\S+|[0-9]{4,8}\b)`)

var diagnosticURL = regexp.MustCompile(`(?i)[a-z][a-z0-9+.-]*:\S+`)

func (a *API) redact(text string) string {
	for _, secret := range []string{a.bundle.ElevenLabsKey, a.bundle.JevKey} {
		if secret != "" {
			text = strings.ReplaceAll(text, secret, "[redacted]")
		}
	}
	if strings.Contains(strings.ToLower(text), "base64") || strings.Contains(text, "-----BEGIN") {
		return "[omitted]"
	}
	return diagnosticURL.ReplaceAllString(sensitive.ReplaceAllString(text, "[redacted]"), "[redacted]")
}
func randomID() string { var b [16]byte; rand.Read(b[:]); return hex.EncodeToString(b[:]) }
func (a *API) record(rec receipt, key, stage, text string) {
	if a.dir == "" || rec.MessageHash == "" {
		return
	}
	now := a.now()
	if now.Sub(rec.Start) >= retention {
		return
	}
	d := diagnostic{now.UTC(), rec.Start, rec.Bot, rec.MessageHash, key, stage, a.redact(text), now.Sub(rec.Start).Milliseconds()}
	b, _ := json.Marshal(d)
	path := filepath.Join(a.dir, randomID()+".json")
	if os.WriteFile(path, b, 0600) != nil {
		log.Print("mobile diagnostics write failed")
		return
	}
	a.expire(path, rec.Start)
}
func (a *API) expire(path string, at time.Time) {
	delay := at.Add(retention).Sub(a.now())
	remove := func() {
		if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			log.Print("mobile diagnostic expiry failed")
			time.AfterFunc(time.Minute, func() { a.expire(path, at) })
		}
	}
	if delay <= 0 {
		remove()
	} else {
		time.AfterFunc(delay, remove)
	}
}
func (a *API) Diagnostics(data string) error {
	a.dir = filepath.Join(data, "mobile-diagnostics")
	if err := os.MkdirAll(a.dir, 0700); err != nil {
		return err
	}
	entries, err := os.ReadDir(a.dir)
	if err != nil {
		return err
	}
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		path := filepath.Join(a.dir, e.Name())
		b, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		var d diagnostic
		if json.Unmarshal(b, &d) != nil || d.Start.After(a.now()) {
			d.Start = time.Time{}
		}
		a.expire(path, d.Start)
	}
	return nil
}
