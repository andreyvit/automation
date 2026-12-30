package mobile

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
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
	FollowID        string
	AllowNavigation bool
	Start           time.Time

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
	var input struct {
		CommandID, MessageID, Text string
		RouteID                    routePin    `json:"routeId"`
		Image                      messageJPEG `json:"imageJPEGBase64"`
	}
	// A photo upload can outlast the listener deadlines. Leave time to
	// report a read timeout, then budget separately for the 20s dispatch.
	ctl := http.NewResponseController(w)
	readBy := time.Now().Add(time.Minute)
	_ = ctl.SetReadDeadline(readBy)
	_ = ctl.SetWriteDeadline(readBy.Add(5 * time.Second))
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxMessageBody))
	d.DisallowUnknownFields()
	decodeErr := d.Decode(&input)
	var trailingErr error
	if decodeErr == nil {
		trailingErr = d.Decode(new(any))
	}
	_ = ctl.SetWriteDeadline(time.Now().Add(30 * time.Second))
	var transport net.Error
	if (errors.As(decodeErr, &transport) || errors.As(trailingErr, &transport)) && transport.Timeout() {
		fail(w, 408, "request_timeout")
		return
	}
	if decodeErr != nil || trailingErr != io.EOF || strings.TrimSpace(input.CommandID) == "" || len(input.CommandID) > 256 || strings.TrimSpace(input.MessageID) == "" || len(input.MessageID) > 256 || strings.TrimSpace(input.Text) == "" || len(utf16.Encode([]rune(input.Text))) > 120000 {
		fail(w, 422, "invalid_request")
		return
	}
	// Check even on the first attempt, before binding the command to a thread.
	if input.RouteID != "" && string(input.RouteID) != a.routeID(bot, thread) {
		fail(w, 409, "route_changed")
		return
	}
	// Reserve before dispatch so an ambiguous send can only be retried with the
	// same content and destination. Concurrent attempts share T3's command ID.
	key := digest(device, input.CommandID)

	rec := receipt{AllowNavigation: bridge.WantsNavigation(input.Text), Start: a.now().UTC(), MessageHash: digest(input.MessageID), AllowOpen: bridge.WantsLink(input.Text), Installation: device, Bot: bot, Thread: thread, Fingerprint: digest(input.MessageID, input.Text)}
	if input.Image != nil {
		// Preserve the original fingerprint for text-only clients and old receipts.
		rec.Fingerprint = digest(input.MessageID, input.Text, fmt.Sprintf("%x", sha256.Sum256(input.Image)))
	}
	err := a.db.Update(func(tx *bolt.Tx) error {
		old, err := loadReceipt(tx, key)
		if err != nil {
			return err
		}
		if old.Installation == "" {
			return saveReceipt(tx, key, rec)
		}
		rec.FollowID = old.FollowID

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
	userID := bridge.HistoryID(thread, bridge.CommandKey("mobile:"+key))
	if rec.Run == "" {
		body, _ := bridge.VerbatimVoiceBody(input.Text)
		a.record(rec, key, "submit", body)
		// Once reserved, a phone disconnect must not cancel dispatch or
		// prevent saving the result for a same-ID retry.
		ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), 20*time.Second)
		defer cancel()
		run, err := a.client.Submit(ctx, bridge.Message{Steer: true, ID: "mobile:" + key, Thread: thread, Text: input.Text, Photos: input.Image.photos()})
		if err != nil || run == "" {
			code := "dispatch_unavailable"
			if r.Header.Get("X-Mobile-Accepted-Receipt") == "1" {
				if errors.Is(err, bridge.ErrAcceptedWithoutRun) {
					// Leave the reservation open for same-ID run recovery.
					a.record(rec, key, "accepted_without_run", "")
					reply(w, 202, map[string]any{"accepted": true, "userMessageId": userID})
					return
				}
				if errors.Is(err, bridge.ErrDispatchRejected) {
					code = "dispatch_rejected"
				}
			}
			a.record(rec, key, code, "")
			fail(w, 503, code)
			return
		}
		rec.Run = run
		// Commands keep independent replay receipts. All steers into one turn
		// share a single device-scoped stream. A delayed retry cannot replace
		// the most recent request's action permissions.
		rec.FollowID = digest("follow", device, bot, thread, run)
		if a.db.Update(func(tx *bolt.Tx) error {
			if err := saveReceipt(tx, key, rec); err != nil {
				return err
			}
			old, err := loadReceipt(tx, rec.FollowID)
			if err != nil {
				return err
			}
			if old.Start.After(rec.Start) {
				return nil
			}
			return saveReceipt(tx, rec.FollowID, rec)
		}) != nil {
			fail(w, 500, "storage_error")
			return
		}
	}
	if rec.FollowID != "" {
		key = rec.FollowID
	}
	reply(w, 200, map[string]any{"userMessageId": userID, "runId": key, "queued": rec.FollowID == ""})
}

type event struct {
	MessageID  string             `json:"messageId,omitempty"`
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
			return event{MessageID: bridge.HistoryID(rec.Thread, result.MessageID), Navigation: result.Navigation, Type: "completed", Text: result.Text, OpenURL: result.OpenURL}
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
	if r.Header.Get("X-Mobile-Questions") == "1" {
		ctx = bridge.WithQuestions(ctx)
	}
	updates := make(chan event)
	done := make(chan event, 1)
	go func() {
		result, err := a.client.Wait(ctx, rec.Thread, rec.Run, func(id, text string) {
			select {
			case updates <- event{Type: "progress", MessageID: bridge.HistoryID(rec.Thread, id), Text: text}:
			case <-ctx.Done():
			}
		})
		if err != nil {
			a.record(rec, key, "wait_unavailable", "")
			done <- event{}
			return
		}
		a.record(rec, key, result.Status, result.Text)
		// A newer steer can arrive while this observer waits.
		if err := a.db.View(func(tx *bolt.Tx) error {
			latest, err := loadReceipt(tx, key)
			if err != nil {
				return err
			}
			if latest.Run != rec.Run || latest.Installation != device || latest.Thread != rec.Thread {
				return conflict
			}
			rec = latest
			return nil
		}); err != nil {
			done <- event{}
			return
		}
		done <- terminal(result, rec)
	}()
	tick := time.NewTicker(8 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case e := <-updates:
			if !a.stillEnrolled(r, device) || !send(e) {
				return
			}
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
	reply(w, 200, map[string]any{"messages": scopedHistory(msgs, device, r.PathValue("bot"), target)})
}
