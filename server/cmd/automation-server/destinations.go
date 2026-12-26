package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net/url"
	"path/filepath"
	"strings"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/t3"
)

// Keep the entire destination in the queue binding and mobile receipt.
// Only the selected client sees the bare thread ID.
type destination struct {
	client bridge.Client
	thread string
}
type destinations map[string]destination

func resolve(routes map[string]string, local *t3.Client, data string) (destinations, error) {
	clients := map[string]*t3.Client{}
	out := destinations{}
	for _, target := range routes {
		if !strings.Contains(target, "://") {
			if target == "" || strings.Contains(target, "#") {
				return nil, errors.New("invalid local destination")
			}
			out[target] = destination{local, target}
			continue
		}
		base, thread, ok := strings.Cut(target, "#")
		u, err := url.Parse(base)
		if !ok || err != nil || u.Scheme != "https" || u.Path != "" || strings.TrimSpace(thread) == "" || strings.Contains(thread, "#") {
			return nil, errors.New("invalid remote destination")
		}
		client := clients[base]
		if client == nil {
			file := fmt.Sprintf("session-%x.json", sha256.Sum256([]byte(base)))
			client, err = t3.New(base, filepath.Join(data, file))
			if err != nil {
				return nil, err
			}
			clients[base] = client
		}
		out[target] = destination{client, thread}
	}
	return out, nil
}

func (d destinations) Submit(ctx context.Context, m bridge.Message) (string, error) {
	dest, ok := d[m.Thread]
	if !ok {
		return "", t3.ErrRejected
	}
	m.Thread = dest.thread
	return dest.client.Submit(ctx, m)
}
func (d destinations) Wait(ctx context.Context, target, id string, progress bridge.Progress) (bridge.Result, error) {
	dest, ok := d[target]
	if !ok {
		return bridge.Result{}, t3.ErrRejected
	}
	return dest.client.Wait(ctx, dest.thread, id, progress)
}

func (d destinations) History(ctx context.Context, target string) ([]bridge.HistoryMessage, error) {
	reader, ok := d[target].client.(bridge.HistoryReader)
	if !ok {
		return nil, t3.ErrRejected
	}
	return reader.History(ctx, d[target].thread)
}

// Keep Mobile-only routes out of Telegram's persisted bindings. The ordered
// Mobile profile list remains the only list returned to enrolled phones.
func (c config) destinations() (map[string]string, error) {
	routes := make(map[string]string, len(c.Bot.Routes)+len(c.MobileRoutes))
	for id, dest := range c.Bot.Routes {
		routes[id] = dest
	}
	for id, dest := range c.MobileRoutes {
		if _, exists := routes[id]; exists {
			return nil, errors.New("mobile route shadows Telegram route")
		}
		listed := false
		if c.Mobile != nil {
			for _, b := range c.Mobile.Bots {
				if b.ID == id {
					listed = true
					break
				}
			}
		}
		if !listed {
			return nil, errors.New("mobile route has no profile")
		}
		routes[id] = dest
	}
	return routes, nil
}

func (d destinations) WatchHistory(ctx context.Context, target string, out chan<- bridge.HistorySnapshot) error {
	dest := d[target]
	reader, ok := dest.client.(bridge.HistoryWatcher)
	if !ok {
		return t3.ErrRejected
	}
	return reader.WatchHistory(ctx, dest.thread, out)
}

func (d destinations) RouteEnvironment(target string) string {
	client, ok := d[target].client.(*t3.Client)
	if !ok || client == nil {
		return ""
	}
	return client.PairedEnvironment()
}

func (d destinations) AnswerQuestion(ctx context.Context, target, id, text string) (bool, error) {
	dest := d[target]
	responder, ok := dest.client.(bridge.QuestionResponder)
	if !ok {
		return false, t3.ErrRejected
	}
	return responder.AnswerQuestion(ctx, dest.thread, id, text)
}
