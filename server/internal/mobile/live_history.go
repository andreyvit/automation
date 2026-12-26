package mobile

import (
	"context"
	"encoding/json"
	"net/http"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

func scopedHistory(rows []bridge.HistoryMessage, device, bot, target string) []bridge.HistoryMessage {
	out := make([]bridge.HistoryMessage, len(rows))
	for i, row := range rows {
		if row.RawRunID != "" {
			row.RunID = digest("follow", device, bot, target, row.RawRunID)
		}
		out[i] = row
	}
	return out
}

func (a *API) liveHistory(w http.ResponseWriter, r *http.Request) {
	device := a.authenticate(w, r)
	if device == "" {
		return
	}
	bot := r.PathValue("bot")
	target := a.routes[bot]
	if target == "" {
		fail(w, 404, "unknown_bot")
		return
	}
	watcher, ok := a.client.(bridge.HistoryWatcher)
	if !ok {
		fail(w, 503, "history_unavailable")
		return
	}
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	updates := make(chan bridge.HistorySnapshot)
	go func() {
		defer close(updates)
		_ = watcher.WatchHistory(ctx, target, updates)
	}()
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "no-store")
	ctl := http.NewResponseController(w)
	tick := time.NewTicker(8 * time.Second)
	defer tick.Stop()
	for {
		var record any = struct{}{}
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		case snap, ok := <-updates:
			if !ok {
				return
			}
			if q := snap.Question; q != nil {
				if route := a.routeID(bot, target); route != "" {
					snap.Question = &bridge.Question{RequestID: route + "." + q.RequestID, Text: q.Text}
				} else {
					snap.Question = nil
				}
			}
			snap.Messages = scopedHistory(snap.Messages, device, bot, target)
			if snap.NewAssistantIDs == nil {
				snap.NewAssistantIDs = []string{}
			}
			record = struct {
				Type string `json:"type"`
				bridge.HistorySnapshot
			}{"snapshot", snap}
		}
		if !a.stillEnrolled(r, device) {
			return
		}
		_ = ctl.SetWriteDeadline(time.Now().Add(15 * time.Second))
		if json.NewEncoder(w).Encode(record) != nil || ctl.Flush() != nil {
			return
		}
	}
}
