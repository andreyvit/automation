// Package bridge defines the boundary between Telegram and T3.
package bridge

import "context"

type Photo struct {
	Name string
	MIME string
	Data []byte
}
type Message struct {
	ID     string // stable, unique across retries
	Thread string
	Text   string
	Photos []Photo
}
type Result struct {
	Navigation *Navigation
	OpenURL    string
	Text       string
	Status     string // completed, failed, interrupted, needs_input
	Link       string
}

// Client separates durable acceptance from waiting for a run to finish.
type Client interface {
	Submit(context.Context, Message) (runID string, err error)
	Wait(ctx context.Context, thread, runID string) (Result, error)
}

type HistoryMessage struct {
	ID        string `json:"id"`
	Role      string `json:"role"`
	Text      string `json:"text"`
	CreatedAt string `json:"createdAt"`
}
type HistoryReader interface {
	History(context.Context, string) ([]HistoryMessage, error)
}
type PhotoCall struct {
	URL      string `json:"url,omitempty"`
	RunKey   string `json:"runKey"`
	AssetID  string `json:"assetId,omitempty"`
	Limit    int    `json:"limit,omitempty"`
	MaxPixel int    `json:"maxPixel,omitempty"`
}
type PhotoVerifier interface {
	PhotoActive(context.Context, string, string, PhotoCall) bool
}
