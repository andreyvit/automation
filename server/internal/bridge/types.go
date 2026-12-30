// Package bridge defines the boundary between Telegram and T3.
package bridge

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"strings"
)

// Steer submissions distinguish the dispatch RPC from the subsequent run
// lookup. Both markers wrap the original error at the call site.
var (
	ErrAcceptedWithoutRun = errors.New("dispatch accepted without a known run")
	ErrDispatchRejected   = errors.New("dispatch rejected")
)

// CommandKey is also the ID of the user message T3 stores.
func CommandKey(id string) string {
	return fmt.Sprintf("automation-%x", sha256.Sum256([]byte(id)))
}

func HistoryID(target, id string) string {
	if id == "" {
		return ""
	}
	if _, thread, remote := strings.Cut(target, "#"); remote {
		target = thread
	}
	return fmt.Sprintf("%x", sha256.Sum256([]byte(target+"\x00"+id)))
}

type HistorySnapshot struct {
	Working         bool             `json:"working"`
	Question        *Question        `json:"question,omitempty"`
	Messages        []HistoryMessage `json:"messages"`
	NewAssistantIDs []string         `json:"newAssistantIds"`
}

type HistoryWatcher interface {
	WatchHistory(context.Context, string, chan<- HistorySnapshot) error
}

type Photo struct {
	Name string
	MIME string
	Data []byte
}
type Message struct {
	Steer  bool
	ID     string // stable, unique across retries
	Thread string
	Text   string
	Photos []Photo
}
type Result struct {
	MessageID  string
	Navigation *Navigation
	OpenURL    string
	Text       string
	Status     string // completed, failed, interrupted, needs_input
	Link       string
}

// Progress receives settled interim messages synchronously before Wait returns.
type Progress func(messageID, text string)

// Client separates durable acceptance from waiting for a run to finish.
type Client interface {
	Submit(context.Context, Message) (runID string, err error)
	Wait(ctx context.Context, thread, runID string, progress Progress) (Result, error)
}

type HistoryMessage struct {
	RawRunID  string `json:"-"`
	RunID     string `json:"runId,omitempty"`
	ID        string `json:"id"`
	Role      string `json:"role"`
	Text      string `json:"text"`
	CreatedAt string `json:"createdAt"`
}
type HistoryReader interface {
	History(context.Context, string) ([]HistoryMessage, error)
}
type PhotoCall struct {
	URL string `json:"url,omitempty"`

	AssetID  string `json:"assetId,omitempty"`
	Limit    int    `json:"limit,omitempty"`
	MaxPixel int    `json:"maxPixel,omitempty"`
}
