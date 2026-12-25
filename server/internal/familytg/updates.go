package familytg

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"path"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/telegram"
)

type Update struct {
	ID                     int64
	Actor                  string // Empty for rejected updates. Advance past these IDs too.
	MessageID              int64
	Text, CallbackID, Data string
	At                     time.Time // Telegram sent time for messages, local receipt time for taps.
	PhotoID, VoiceID       string
	Unsupported            bool
}

type sender struct {
	ID  int64
	Bot *bool `json:"is_bot"`
}
type file struct {
	ID            string `json:"file_id"`
	Name          string `json:"file_name"`
	MIME          string `json:"mime_type"`
	Width, Height int64
	Size          int64 `json:"file_size"`
}
type message struct {
	ID   int64 `json:"message_id"`
	Date int64
	From sender
	Chat struct {
		ID   int64
		Type string
	}
	SenderChat             json.RawMessage `json:"sender_chat"`
	Business               json.RawMessage `json:"business_connection_id"`
	Text, Caption          string
	Photo                  []file
	Document, Voice, Audio *file
}
type callback struct {
	ID, Data string
	From     sender
	Message  message
	Inline   json.RawMessage `json:"inline_message_id"`
	Game     json.RawMessage `json:"game_short_name"`
}

func (c *Client) Poll(ctx context.Context, offset int64) ([]Update, error) {
	if offset < 0 {
		return nil, errInvalid
	}
	var batch []map[string]json.RawMessage
	if err := c.call(ctx, "getUpdates", map[string]any{"offset": offset, "timeout": 30, "allowed_updates": []string{"message", "callback_query"}}, &batch); err != nil {
		return nil, err
	}
	out := make([]Update, 0, len(batch))
	for _, item := range batch {
		var id *int64
		if json.Unmarshal(item["update_id"], &id) != nil || id == nil || *id < 0 || *id >= 1<<63-1 {
			return nil, errResponse
		}
		u := c.parse(item)
		u.ID = *id
		out = append(out, u)
	}
	return out, nil
}

func (c *Client) parse(item map[string]json.RawMessage) Update {
	if len(item) != 2 {
		return Update{}
	}
	var m message
	var from sender
	var u Update
	if raw, ok := item["callback_query"]; ok {
		var q callback
		if json.Unmarshal(raw, &q) != nil || q.Inline != nil || q.Game != nil || !validText(q.ID, 256) || !validData(q.Data) {
			return Update{}
		}
		// The message belongs to the bot. The tap belongs to callback_query.from.
		m, from = q.Message, q.From
		u.CallbackID, u.Data, u.At = q.ID, q.Data, time.Now().UTC()
	} else {
		if json.Unmarshal(item["message"], &m) != nil || m.Date <= 0 || m.Date > 253402300799 {
			return Update{}
		}
		from = m.From
		u.At = time.Unix(m.Date, 0).UTC()
	}
	if from.Bot == nil || *from.Bot || m.Chat.Type != "private" || from.ID != m.Chat.ID || m.ID <= 0 || m.SenderChat != nil || m.Business != nil {
		return Update{}
	}
	for actor, id := range c.ids {
		if id == from.ID {
			u.Actor = actor
		}
	}
	if u.Actor == "" {
		return Update{}
	}
	u.MessageID = m.ID
	if u.CallbackID != "" {
		return u
	}
	kinds := 0
	for _, present := range []bool{m.Text != "", m.Photo != nil, m.Document != nil, m.Voice != nil, m.Audio != nil} {
		if present {
			kinds++
		}
	}
	if kinds > 1 || m.Text != "" && m.Caption != "" {
		return Update{}
	}
	u.Text = m.Caption
	switch {
	case m.Text != "":
		u.Text = m.Text
	case m.Voice != nil:
		u.VoiceID = m.Voice.ID
	case m.Audio != nil:
		u.VoiceID = m.Audio.ID
	case m.Document != nil:
		if strings.HasPrefix(strings.ToLower(m.Document.MIME), "image/") || isImageName(m.Document.Name) {
			u.PhotoID = m.Document.ID
		}
	case len(m.Photo) > 0:
		var area, size int64
		for _, p := range m.Photo {
			if p.Width <= 0 || p.Height <= 0 || p.Width > 100000 || p.Height > 100000 || p.ID == "" {
				return Update{}
			}
			if a := p.Width * p.Height; a > area || a == area && p.Size > size {
				area, size, u.PhotoID = a, p.Size, p.ID
			}
		}
	}
	u.Unsupported = m.Text == "" && u.PhotoID == "" && u.VoiceID == ""
	return u
}

func isImageName(name string) bool {
	switch strings.ToLower(path.Ext(name)) {
	case ".jpg", ".jpeg", ".png", ".webp", ".gif":
		return true
	}
	return false
}

// Prepare runs outside the poll loop. Each message from the member gets its own turn.
func (c *Client) Prepare(ctx context.Context, u Update) (bridge.Message, error) {
	if u.Actor != "member" || u.CallbackID != "" || u.Unsupported || u.PhotoID != "" && u.VoiceID != "" || u.PhotoID == "" && u.VoiceID == "" && u.Text == "" {
		return bridge.Message{}, errInvalid
	}
	msg, err := c.media.Prepare(ctx, []telegram.Update{{Text: u.Text, PhotoID: u.PhotoID, VoiceID: u.VoiceID}})
	if telegram.TemporaryMedia(err) {
		return bridge.Message{}, errRetry
	}
	if err != nil {
		return bridge.Message{}, err
	}
	// The personal bot assumes JPEG. Image documents may use other T3 formats.
	for i := range msg.Photos {
		p := &msg.Photos[i]
		p.MIME = http.DetectContentType(p.Data)
		switch p.MIME {
		case "image/jpeg", "image/png", "image/gif", "image/webp":
			p.Name = "photo." + strings.TrimPrefix(p.MIME, "image/")
		default:
			return bridge.Message{}, errors.New("familytg: unsupported image format")
		}
	}
	return msg, nil
}
