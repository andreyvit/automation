// Package telegram handles Bot API transport and voice transcription.
// Callers authorize updates before passing them to Prepare.
package telegram

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

type Client struct {
	token, scribeKey string
	base, scribeURL  string
	http             *http.Client
}

func New(token, scribeKey string) *Client {
	return &Client{
		token:     token,
		scribeKey: scribeKey,
		base:      "https://api.telegram.org",
		scribeURL: "https://api.elevenlabs.io/v1/speech-to-text",
		http: &http.Client{
			Timeout:       2 * time.Minute,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}
}

type Update struct {
	ID, Chat, Sender, Message, ReplyTo int64
	Private                            bool
	Text, Album, PhotoID, VoiceID      string
	Unsupported                        bool
}

type incoming struct {
	ID      int64 `json:"update_id"`
	Message *struct {
		ID   int64 `json:"message_id"`
		Chat struct {
			ID   int64
			Type string
		}
		From  struct{ ID int64 }
		Reply struct {
			ID int64 `json:"message_id"`
		} `json:"reply_to_message"`
		ExternalReply *struct{} `json:"external_reply"`
		Text, Caption string
		Album         string `json:"media_group_id"`
		Photo         []struct {
			FileID        string `json:"file_id"`
			Width, Height int64
		}
		Voice struct {
			FileID string `json:"file_id"`
		}
	}
}

func (c *Client) Poll(ctx context.Context, offset int64) ([]Update, error) {
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	var batch []incoming
	if err := c.call(ctx, "getUpdates", map[string]any{"offset": offset, "timeout": 30, "allowed_updates": []string{}}, &batch); err != nil {
		return nil, err
	}
	out := make([]Update, 0, len(batch))
	for _, item := range batch {
		u := Update{ID: item.ID, Unsupported: true}
		if m := item.Message; m != nil {
			u.Chat, u.Sender, u.Message, u.ReplyTo = m.Chat.ID, m.From.ID, m.ID, m.Reply.ID
			u.Private = m.Chat.Type == "private"
			u.Album, u.VoiceID, u.Text = m.Album, m.Voice.FileID, m.Text
			var area int64
			for _, p := range m.Photo {
				if p.Width*p.Height >= area {
					area = p.Width * p.Height
					u.PhotoID = p.FileID
				}
			}
			// External replies have no local message ID to resolve.
			u.Unsupported = m.ExternalReply != nil || (u.Text == "" && u.PhotoID == "" && u.VoiceID == "")
			if u.Text == "" {
				u.Text = m.Caption
			}
		}
		out = append(out, u)
	}
	return out, nil
}

// Only retry a single chunk when non-delivery is known. A timeout after
// writing the request, or a gateway error alone, proves nothing.
type retryable struct {
	error
	after time.Duration
}

type temporaryMedia struct{ error }

// TemporaryMedia reports transient preparation failures. A media retry
// cannot duplicate a chat message, even if the provider lost its response.
func TemporaryMedia(err error) bool {
	var temporary *temporaryMedia
	return errors.As(err, &temporary)
}

func temporaryStatus(code int) bool {
	return code == http.StatusRequestTimeout || code == http.StatusTooManyRequests || (code >= 500 && code < 600)
}

func (c *Client) Send(ctx context.Context, chat int64, text string) (int64, error) {
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	for delay := time.Second; ; delay = min(15*time.Second, delay*2) {
		id, err := c.sendOnce(ctx, chat, text)
		var retry *retryable
		if !errors.As(err, &retry) {
			return id, err
		}
		select {
		case <-ctx.Done():
			return 0, ctx.Err()
		case <-time.After(max(delay, retry.after)):
		}
	}
}

func (c *Client) sendOnce(ctx context.Context, chat int64, text string) (int64, error) {
	var result struct {
		ID int64 `json:"message_id"`
	}
	err := c.call(ctx, "sendMessage", map[string]any{"chat_id": chat, "text": text, "link_preview_options": map[string]bool{"is_disabled": true}}, &result)
	if err != nil {
		return 0, err
	}
	if result.ID <= 0 {
		return 0, errors.New("telegram sendMessage: missing message ID")
	}
	return result.ID, nil
}

func (c *Client) call(ctx context.Context, method string, args, result any) error {
	b, err := json.Marshal(args)
	if err != nil {
		return errors.New("telegram: invalid request")
	}
	data, err := c.request(ctx, "telegram "+method, c.base+"/bot"+c.token+"/"+method, "application/json", bytes.NewReader(b), 8<<20)
	if err != nil {
		return err
	}
	var res struct {
		OK     bool
		Result json.RawMessage
		Code   int `json:"error_code"`
	}
	if json.Unmarshal(data, &res) != nil {
		return fmt.Errorf("telegram %s: invalid response", method)
	}
	if !res.OK {
		safe := fmt.Errorf("telegram %s: API error %d", method, res.Code)
		if method == "getFile" && temporaryStatus(res.Code) {
			return &temporaryMedia{safe}
		}
		return safe
	}
	if bytes.Equal(res.Result, []byte("null")) || json.Unmarshal(res.Result, result) != nil {
		return fmt.Errorf("telegram %s: invalid result", method)
	}
	return nil
}

// Never return URLs, response bodies or underlying HTTP errors. They can
// contain credentials or private messages.
func (c *Client) request(ctx context.Context, op, url, contentType string, body io.Reader, limit int64) ([]byte, error) {
	method := http.MethodGet
	if body != nil {
		method = http.MethodPost
	}
	req, err := http.NewRequestWithContext(ctx, method, url, body)
	if err != nil {
		return nil, fmt.Errorf("%s: invalid request", op)
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	if url == c.scribeURL {
		req.Header.Set("xi-api-key", c.scribeKey)
	}
	media := op == "telegram getFile" || op == "telegram download" || op == "scribe"
	resp, err := c.http.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		safe := fmt.Errorf("%s: request failed", op)
		if media {
			return nil, &temporaryMedia{safe}
		}
		var dial *net.OpError
		if errors.As(err, &dial) && dial.Op == "dial" {
			return nil, &retryable{safe, 0}
		}
		return nil, safe
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		safe := fmt.Errorf("%s: HTTP %d", op, resp.StatusCode)
		if media && temporaryStatus(resp.StatusCode) {
			return nil, &temporaryMedia{safe}
		}
		// A gateway can emit Telegram-shaped JSON after the upstream accepted the send.
		if resp.StatusCode == http.StatusBadGateway || resp.StatusCode == http.StatusGatewayTimeout {
			return nil, safe
		}
		if op == "telegram sendMessage" && (resp.StatusCode == 429 || resp.StatusCode >= 500) {
			var response struct {
				OK         *bool
				Code       int `json:"error_code"`
				Parameters struct {
					RetryAfter int `json:"retry_after"`
				}
			}
			_ = json.NewDecoder(io.LimitReader(resp.Body, 8192)).Decode(&response)
			if resp.StatusCode == 429 || (response.OK != nil && !*response.OK && response.Code == resp.StatusCode) {
				seconds, _ := strconv.Atoi(resp.Header.Get("Retry-After"))
				return nil, &retryable{safe, time.Duration(min(90, max(0, seconds, response.Parameters.RetryAfter))) * time.Second}
			}
		}
		return nil, safe
	}
	if resp.ContentLength > limit {
		return nil, fmt.Errorf("%s: response too large", op)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		safe := fmt.Errorf("%s: read failed", op)
		if media {
			return nil, &temporaryMedia{safe}
		}
		return nil, safe
	}
	if int64(len(b)) > limit {
		return nil, fmt.Errorf("%s: response too large", op)
	}
	return b, nil
}

func (c *Client) download(ctx context.Context, id string, limit int64) ([]byte, error) {
	var file struct {
		Path string `json:"file_path"`
		Size int64  `json:"file_size"`
	}
	if err := c.call(ctx, "getFile", map[string]string{"file_id": id}, &file); err != nil {
		return nil, err
	}
	if file.Path == "" || file.Size > limit {
		return nil, errors.New("telegram: missing or oversized file")
	}
	b, err := c.request(ctx, "telegram download", c.base+"/file/bot"+c.token+"/"+file.Path, "", nil, limit)
	if err != nil {
		return nil, err
	}
	if len(b) == 0 || file.Size > 0 && int64(len(b)) != file.Size {
		return nil, &temporaryMedia{errors.New("telegram: incomplete file")}
	}
	return b, nil
}

func (c *Client) transcribe(ctx context.Context, id string) (string, error) {
	if c.scribeKey == "" {
		return "", errors.New("scribe: missing API key")
	}
	audio, err := c.download(ctx, id, 20<<20)
	if err != nil {
		return "", err
	}
	var body bytes.Buffer
	w := multipart.NewWriter(&body)
	// bytes.Buffer writes cannot fail. Leave language detection to Scribe.
	w.WriteField("model_id", "scribe_v3")
	w.WriteField("tag_audio_events", "false")
	part, err := w.CreateFormFile("file", "voice.ogg")
	if err != nil {
		return "", errors.New("scribe: invalid upload")
	}
	part.Write(audio)
	w.Close()
	b, err := c.request(ctx, "scribe", c.scribeURL, w.FormDataContentType(), &body, 8<<20)
	if err != nil {
		return "", err
	}
	var result struct{ Text string }
	if json.Unmarshal(b, &result) != nil || strings.TrimSpace(result.Text) == "" {
		return "", errors.New("scribe: no transcript")
	}
	return strings.TrimSpace(result.Text), nil
}

func (c *Client) Prepare(ctx context.Context, updates []Update) (bridge.Message, error) {
	var msg bridge.Message
	var lines []string
	for _, u := range updates {
		if err := ctx.Err(); err != nil {
			return bridge.Message{}, err
		}
		if u.Unsupported {
			return bridge.Message{}, errors.New("telegram: unsupported message")
		}
		if u.Text != "" {
			lines = append(lines, u.Text)
		}
		if u.PhotoID != "" {
			if len(msg.Photos) >= 10 {
				return bridge.Message{}, errors.New("telegram: too many photos")
			}
			data, err := c.download(ctx, u.PhotoID, 10<<20)
			if err != nil {
				return bridge.Message{}, err
			}
			msg.Photos = append(msg.Photos, bridge.Photo{Name: fmt.Sprintf("photo-%d.jpg", len(msg.Photos)+1), MIME: "image/jpeg", Data: data})
		}
		if u.VoiceID != "" {
			text, err := c.transcribe(ctx, u.VoiceID)
			if err != nil {
				return bridge.Message{}, err
			}
			lines = append(lines, text)
		}
	}
	msg.Text = strings.Join(lines, "\n")
	return msg, nil
}
