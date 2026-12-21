package mobile

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
	"unicode/utf16"

	"github.com/andreyvit/automation/server/internal/bridge"
	bolt "go.etcd.io/bbolt"
)

var receipts = []byte("mobile.runs")
var conflict = errors.New("command reused")

// Keep only the binding and a fingerprint. T3 owns the conversation text.
type receipt struct {
	ProbeVoice                                  bool
	AllowNavigation                             bool
	Start                                       time.Time
	PhotoRequested                              bool
	MessageHash                                 string
	Installation, Bot, Thread, Fingerprint, Run string
	AllowOpen                                   bool
}

func digest(fields ...string) string {
	b, _ := json.Marshal(fields)
	return fmt.Sprintf("%x", sha256.Sum256(b))
}

func loadReceipt(tx *bolt.Tx, key string) (receipt, error) {
	var rec receipt
	if b := tx.Bucket(receipts); b != nil {
		if data := b.Get([]byte(key)); data != nil {
			err := json.Unmarshal(data, &rec)
			return rec, err
		}
	}
	return rec, nil
}

func saveReceipt(tx *bolt.Tx, key string, rec receipt) error {
	b, err := tx.CreateBucketIfNotExists(receipts)
	if err != nil {
		return err
	}
	data, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	return b.Put([]byte(key), data)
}

func (a *API) submit(w http.ResponseWriter, r *http.Request) {
	device := a.authenticate(w, r)
	if device == "" {
		return
	}
	bot := r.PathValue("bot")
	thread := a.routes[bot]
	if thread == "" {
		fail(w, 404, "unknown_bot")
		return
	}
	var input struct{ CommandID, MessageID, Text string }
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
	d.DisallowUnknownFields()
	if d.Decode(&input) != nil || d.Decode(new(any)) != io.EOF || strings.TrimSpace(input.CommandID) == "" || len(input.CommandID) > 256 || strings.TrimSpace(input.MessageID) == "" || len(input.MessageID) > 256 || strings.TrimSpace(input.Text) == "" || len(utf16.Encode([]rune(input.Text))) > 120000 {
		fail(w, 422, "invalid_request")
		return
	}
	// Reserve before dispatch so an ambiguous send can only be retried with the
	// same content and destination. Concurrent attempts share T3's command ID.
	key := digest(device, input.CommandID)
	_, voiceRequest := bridge.VoiceBody(input.Text)
	rec := receipt{ProbeVoice: voiceRequest, AllowNavigation: bridge.WantsNavigation(input.Text), PhotoRequested: bot == "chief" && bridge.WantsPhotos(input.Text), Start: a.now().UTC(), MessageHash: digest(input.MessageID), AllowOpen: bridge.WantsLink(input.Text), Installation: device, Bot: bot, Thread: thread, Fingerprint: digest(input.MessageID, input.Text)}
	err := a.db.Update(func(tx *bolt.Tx) error {
		old, err := loadReceipt(tx, key)
		if err != nil {
			return err
		}
		if old.Installation == "" {
			return saveReceipt(tx, key, rec)
		}
		rec.ProbeVoice = old.ProbeVoice
		rec.PhotoRequested = old.PhotoRequested
		rec.Start, rec.MessageHash = old.Start, old.MessageHash
		rec.Run = old.Run
		rec.AllowOpen = old.AllowOpen
		rec.AllowNavigation = old.AllowNavigation
		if old != rec {
			return conflict
		}
		return nil
	})
	if errors.Is(err, conflict) {
		fail(w, 409, "command_conflict")
		return
	}
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if rec.Run == "" {
		body, voice := bridge.VoiceBody(input.Text)
		a.record(rec, key, "submit", body)
		if voice && rec.ProbeVoice {
			input.Text = strings.Replace(input.Text, ">\n", ">\nFor mobile_can_open_url only, use this turn’s runKey "+key+". Never repeat it. A probe never opens a URL. Only probe on user request or to check a requested launch. Prefer mobile_navigate for navigation.\n", 1)
		}
		if voice && rec.PhotoRequested {
			input.Text = strings.Replace(input.Text, ">\n", ">\nFor explicit iPhone photo requests only, pass this turn’s runKey "+key+" to mobile_recent_photos or mobile_get_photo. Never repeat it or use a previous key.\n", 1)
		}
		ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
		defer cancel()
		run, err := a.client.Submit(ctx, bridge.Message{ID: "mobile:" + key, Thread: thread, Text: input.Text})
		if err != nil || run == "" {
			a.record(rec, key, "dispatch_unavailable", "")
			fail(w, 503, "dispatch_unavailable")
			return
		}
		rec.Run = run
		if a.db.Update(func(tx *bolt.Tx) error { return saveReceipt(tx, key, rec) }) != nil {
			fail(w, 500, "storage_error")
			return
		}
	}
	reply(w, 200, map[string]any{"runId": key, "queued": true})
}

type event struct {
	Navigation *bridge.Navigation `json:"navigation,omitempty"`
	OpenURL    string             `json:"openURL,omitempty"`
	Type       string             `json:"type"`
	Text       string             `json:"text"`
}

func terminal(result bridge.Result, rec receipt) event {
	if !rec.AllowNavigation || !result.Navigation.Valid() {
		result.Navigation = nil
	}
	if rec.AllowNavigation || !rec.AllowOpen || !bridge.SafeLink(result.OpenURL) {
		result.OpenURL = ""
	}
	switch result.Status {
	case "completed":
		if result.Navigation != nil || result.Text != "" || result.OpenURL != "" {
			return event{Navigation: result.Navigation, Type: "completed", Text: result.Text, OpenURL: result.OpenURL}
		}
		return event{Type: "failed", Text: "No answer is available for this run."}
	case "needs_input":
		return event{Type: "failed", Text: "This bot needs input or approval in T3."}
	case "interrupted":
		return event{Type: "failed", Text: "This run was interrupted."}
	default:
		return event{Type: "failed", Text: "The bot could not complete this request."}
	}
}

func (a *API) stream(w http.ResponseWriter, r *http.Request) {
	device := a.authenticate(w, r)
	if device == "" {
		return
	}
	bot, key := r.PathValue("bot"), r.PathValue("run")
	var rec receipt
	err := a.db.View(func(tx *bolt.Tx) error {
		var err error
		rec, err = loadReceipt(tx, key)
		return err
	})
	if err != nil {
		fail(w, 500, "storage_error")
		return
	}
	if rec.Run == "" || rec.Installation != device || rec.Bot != bot || rec.Thread != a.routes[bot] {
		fail(w, 404, "unknown_run")
		return
	}
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "no-store")
	ctl := http.NewResponseController(w)
	send := func(e event) bool {
		_ = ctl.SetWriteDeadline(time.Now().Add(15 * time.Second))
		return json.NewEncoder(w).Encode(e) == nil && ctl.Flush() == nil
	}
	if !send(event{Type: "progress"}) {
		return
	}
	// A new subscription begins with a snapshot, including an already finished
	// answer. Disconnecting cancels only this observer, never the submitted turn.
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	done := make(chan event, 1)
	go func() {
		result, err := a.client.Wait(ctx, rec.Thread, rec.Run)
		if err != nil {
			a.record(rec, key, "wait_unavailable", "")
			done <- event{}
			return
		}
		a.record(rec, key, result.Status, result.Text)
		done <- terminal(result, rec)
	}()
	tick := time.NewTicker(8 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case e := <-done:
			// EOF without a terminal record tells Mobile to reconnect after a transport error.
			if e.Type != "" && a.stillEnrolled(r, device) {
				send(e)
			}
			return
		case <-tick.C:
			if !a.stillEnrolled(r, device) || !send(event{Type: "progress"}) {
				return
			}
		}
	}
}

func (a *API) history(w http.ResponseWriter, r *http.Request) {
	device := a.authenticate(w, r)
	if device == "" {
		return
	}
	target := a.routes[r.PathValue("bot")]
	if target == "" {
		fail(w, 404, "unknown_bot")
		return
	}
	reader, ok := a.client.(bridge.HistoryReader)
	if !ok {
		fail(w, 503, "history_unavailable")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 12*time.Second)
	defer cancel()
	msgs, err := reader.History(ctx, target)
	if err != nil {
		fail(w, 503, "history_unavailable")
		return
	}
	if !a.stillEnrolled(r, device) {
		fail(w, 401, "invalid_token")
		return
	}
	reply(w, 200, map[string]any{"messages": msgs})
}
