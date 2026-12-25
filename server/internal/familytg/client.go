// Package familytg handles the separate two-person family bot.
package familytg

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/andreyvit/automation/server/internal/telegram"
)

type Client struct {
	endpoint string
	http     *http.Client
	ids      map[string]int64
	media    *telegram.Client
}

func New(token string, memberID, ownerID int64, scribeKey ...string) (*Client, error) {
	if token == "" || len(token) > 256 || strings.Trim(token, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-:") != "" || memberID <= 0 || ownerID <= 0 || memberID == ownerID || len(scribeKey) > 1 {
		return nil, errors.New("familytg: invalid configuration")
	}
	var key string
	if len(scribeKey) == 1 {
		key = scribeKey[0]
	}
	return &Client{
		endpoint: "https://api.telegram.org/bot" + token + "/",
		http:     &http.Client{Timeout: 45 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }},
		ids:      map[string]int64{"member": memberID, "owner": ownerID},
		media:    telegram.New(token, key),
	}, nil
}

// ErrConflict means another poller or webhook conflicts with getUpdates. Stop polling.
var ErrConflict = errors.New("familytg: polling conflict")

var (
	errRejected = errors.New("familytg: Telegram rejected request")
	errInvalid  = errors.New("familytg: invalid input")
	errResponse = errors.New("familytg: invalid response")
	errRetry    = errors.New("familytg: temporary failure before delivery")
)

// Retryable reports only transient failures with known non-delivery.
func Retryable(err error) bool { return errors.Is(err, errRetry) }

// Rejected reports confirmed non-delivery, including temporary failures.
// A missing acknowledgment alone does not establish rejection.
func Rejected(err error) bool { return Retryable(err) || errors.Is(err, errRejected) }

func (c *Client) call(ctx context.Context, method string, payload, result any) error {
	if method != "getUpdates" {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return errInvalid
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint+method, bytes.NewReader(body))
	if err != nil {
		return errInvalid
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := c.http.Do(req)
	// Never expose the token-bearing URL, provider descriptions or response bodies.
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		var op *net.OpError
		if errors.As(err, &op) && op.Op == "dial" {
			return errRetry
		}
		return errors.New("familytg: request failed")
	}
	defer res.Body.Close()
	if method == "getUpdates" && res.StatusCode == http.StatusConflict {
		return ErrConflict
	}
	const limit = 8 << 20
	b, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	var reply struct {
		OK     *bool
		Code   int `json:"error_code"`
		Result json.RawMessage
	}
	readOK := err == nil && len(b) <= limit && utf8.Valid(b)
	valid := readOK && json.Unmarshal(b, &reply) == nil && reply.OK != nil
	if method == "getUpdates" && valid && !*reply.OK && reply.Code == http.StatusConflict {
		return ErrConflict
	}
	rejected := valid && !*reply.OK && reply.Result == nil
	if rejected && (res.StatusCode == http.StatusOK || res.StatusCode == reply.Code) &&
		(reply.Code == http.StatusBadRequest || reply.Code == http.StatusForbidden) {
		return fmt.Errorf("%w (API %d)", errRejected, reply.Code)
	}
	if status := res.StatusCode; status != 200 {
		if status == http.StatusTooManyRequests {
			return errRetry
		}
		// A gateway timeout or bad gateway can follow successful delivery.
		if status >= 500 && status != 502 && status != 504 && rejected && reply.Code == status {
			return errRetry
		}
		return fmt.Errorf("familytg: HTTP %d", status)
	}
	if !valid || !*reply.OK || bytes.Equal(reply.Result, []byte("null")) || json.Unmarshal(reply.Result, result) != nil {
		return errResponse
	}
	return nil
}

type Button struct {
	Text string `json:"text"`
	Data string `json:"callback_data"`
}

func validText(s string, max int) bool {
	return strings.TrimSpace(s) != "" && utf8.ValidString(s) && utf8.RuneCountInString(s) <= max
}
func validData(s string) bool { return len(s) > 0 && len(s) <= 64 && utf8.ValidString(s) }

func (c *Client) Send(ctx context.Context, actor, text string, buttons [][]Button) (int64, error) {
	id := c.ids[actor]
	if id == 0 || !validText(text, 4096) {
		return 0, errInvalid
	}
	payload := map[string]any{"chat_id": id, "text": text, "link_preview_options": map[string]bool{"is_disabled": true}}
	if len(buttons) > 0 {
		count := 0
		for _, row := range buttons {
			count += len(row)
			if len(row) == 0 || len(row) > 8 || count > 100 {
				return 0, errInvalid
			}
			for _, b := range row {
				if !validText(b.Text, 64) || !validData(b.Data) {
					return 0, errInvalid
				}
			}
		}
		payload["reply_markup"] = map[string]any{"inline_keyboard": buttons}
	}
	var m struct {
		ID int64 `json:"message_id"`
	}
	if err := c.call(ctx, "sendMessage", payload, &m); err != nil {
		return 0, err
	}
	if m.ID <= 0 {
		return 0, errResponse
	}
	return m.ID, nil
}

func (c *Client) Answer(ctx context.Context, callbackID, text string) error {
	if !validText(callbackID, 256) || !utf8.ValidString(text) || utf8.RuneCountInString(text) > 200 {
		return errInvalid
	}
	var ok bool
	if err := c.call(ctx, "answerCallbackQuery", map[string]string{"callback_query_id": callbackID, "text": text}, &ok); err != nil {
		return err
	}
	if !ok {
		return errResponse
	}
	return nil
}

func (c *Client) Clear(ctx context.Context, actor string, messageID int64) error {
	id := c.ids[actor]
	if id == 0 || messageID <= 0 {
		return errInvalid
	}
	var m struct {
		ID int64 `json:"message_id"`
	}
	if err := c.call(ctx, "editMessageReplyMarkup", map[string]any{"chat_id": id, "message_id": messageID, "reply_markup": map[string]any{"inline_keyboard": [][]Button{}}}, &m); err != nil {
		return err
	}
	if m.ID != messageID {
		return errResponse
	}
	return nil
}
