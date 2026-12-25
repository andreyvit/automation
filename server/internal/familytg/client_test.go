package familytg

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"reflect"
	"strings"
	"testing"
	"time"
)

type transport func(*http.Request) (*http.Response, error)

func (f transport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
func response(status int, body string) (*http.Response, error) {
	return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body))}, nil
}
func client(t *testing.T, rt transport) *Client {
	t.Helper()
	c, err := New("fake-token", 11, 22, "fake-key")
	if err != nil {
		t.Fatal(err)
	}
	c.http.Transport = rt
	return c
}

func TestPoll(t *testing.T) {
	const msg = `{"message_id":9,"date":123,"from":{"id":11,"is_bot":false},"chat":{"type":"private","id":11},"text":"hi"}`
	const cb = `{"id":"tap","data":"night","from":{"id":22,"is_bot":false},"message":{"from":{"id":77,"is_bot":true},"message_id":8,"chat":{"id":22,"type":"private"},"date":1}}`
	var items []string
	add := func(fields string) { items = append(items, fmt.Sprintf(`{"update_id":%d,%s}`, 100+len(items), fields)) }
	add(`"message":` + msg)
	add(`"callback_query":` + cb)
	for _, bad := range []string{
		strings.Replace(msg, "11", "22", 1), strings.ReplaceAll(msg, "11", "33"),
		strings.Replace(msg, "private", "group", 1), strings.Replace(msg, "false", "true", 1),
		strings.Replace(msg, `,"is_bot":false`, "", 1), strings.Replace(msg, `"date"`, `"sender_chat":{},"date"`, 1),
		strings.Replace(msg, "false", `"false"`, 1), "null",
	} {
		add(`"message":` + bad)
	}
	add(`"message":` + msg + `,"callback_query":` + cb)
	add(`"edited_message":` + msg)
	for _, bad := range []string{strings.Replace(cb, "22", "11", 1), strings.Replace(cb, "private", "channel", 1), strings.Replace(cb, "false", "true", 1), strings.Replace(cb, `"message"`, `"inline_message_id"`, 1), strings.Replace(cb, "night", strings.Repeat("я", 33), 1)} {
		add(`"callback_query":` + bad)
	}
	c := client(t, func(r *http.Request) (*http.Response, error) {
		checkRequest(t, r, "getUpdates", `{"offset":100,"timeout":30,"allowed_updates":["message","callback_query"]}`)
		return response(200, `{"ok":true,"result":[`+strings.Join(items, ",")+`]}`)
	})
	before := time.Now()
	got, err := c.Poll(t.Context(), 100)
	if err != nil || len(got) != len(items) {
		t.Fatal(got, err)
	}
	if got[0] != (Update{ID: 100, MessageID: 9, Actor: "member", Text: "hi", At: time.Unix(123, 0).UTC()}) {
		t.Fatal(got[0])
	}
	if u := got[1]; u.Actor != "owner" || u.MessageID != 8 || u.CallbackID != "tap" || u.Data != "night" || u.At.Before(before) {
		t.Fatal(u)
	}
	for i, u := range got[2:] {
		if u != (Update{ID: int64(102 + i)}) {
			t.Errorf("unexpected data %+v", u)
		}
	}
}

func checkRequest(t *testing.T, r *http.Request, method, want string) {
	t.Helper()
	b, _ := io.ReadAll(r.Body)
	var actual, expected any
	if json.Unmarshal(b, &actual) != nil || json.Unmarshal([]byte(want), &expected) != nil || r.Method != "POST" || r.URL.Path != "/botfake-token/"+method || !reflect.DeepEqual(actual, expected) || r.Header.Get("Content-Type") != "application/json" {
		t.Fatalf("%s %s", r.URL.Path, b)
	}
}
func TestOperations(t *testing.T) {
	c := client(t, func(r *http.Request) (*http.Response, error) {
		switch r.URL.Path {
		case "/botfake-token/sendMessage":
			checkRequest(t, r, "sendMessage", `{"chat_id":11,"link_preview_options":{"is_disabled":true},"reply_markup":{"inline_keyboard":[[{"text":"yes","callback_data":"ok"}]]},"text":"hello"}`)
		case "/botfake-token/answerCallbackQuery":
			checkRequest(t, r, "answerCallbackQuery", `{"callback_query_id":"tap","text":"done"}`)
			return response(200, `{"ok":true,"result":true}`)
		default:
			checkRequest(t, r, "editMessageReplyMarkup", `{"chat_id":22,"message_id":5,"reply_markup":{"inline_keyboard":[]}}`)
		}
		return response(200, `{"ok":true,"result":{"message_id":5}}`)
	})
	ctx := t.Context()
	if id, err := c.Send(ctx, "member", "hello", [][]Button{{{"yes", "ok"}}}); err != nil || id != 5 {
		t.Fatal(id, err)
	}
	if err := c.Answer(ctx, "tap", "done"); err != nil {
		t.Fatal(err)
	}
	if err := c.Clear(ctx, "owner", 5); err != nil {
		t.Fatal(err)
	}
}

func TestLimits(t *testing.T) {
	if _, err := New("token", 1, 1); err == nil {
		t.Fatal("shared ID")
	}
	c := client(t, func(*http.Request) (*http.Response, error) { t.Fatal("unexpected request"); return nil, nil })
	ctx := t.Context()
	for _, buttons := range [][][]Button{{{}}, {{{"ok", ""}}}, {{{"ok", strings.Repeat("я", 33)}}}} {
		if _, err := c.Send(ctx, "member", "hi", buttons); err == nil {
			t.Fatal(buttons)
		}
	}
	if _, err := c.Send(ctx, "member", strings.Repeat("a", 4097), nil); err == nil {
		t.Fatal("oversize")
	}
	if _, err := c.Send(ctx, "unknown", "hi", nil); err == nil {
		t.Fatal("actor")
	}
	if c.Answer(ctx, "id", strings.Repeat("a", 201)) == nil || c.Clear(ctx, "member", 0) == nil {
		t.Fatal("invalid operation")
	}
}

func TestRetryable(t *testing.T) {
	for _, tc := range []struct {
		status int
		body   string
		retry  bool
	}{
		{429, "", true}, {500, `{"ok":false,"error_code":500}`, true}, {502, `{"ok":false,"error_code":502}`, false}, {504, "", false}, {503, "private", false}, {200, `{"ok":true,"result":{}}`, false}, {400, `{"description":"private"}`, false}, {0, "dial", true}, {0, "read", false},
	} {
		c := client(t, func(*http.Request) (*http.Response, error) {
			if tc.status == 0 {
				return nil, &net.OpError{Op: tc.body, Err: errors.New("private")}
			}
			return response(tc.status, tc.body)
		})
		_, err := c.Send(t.Context(), "member", "private", nil)
		if err == nil || Retryable(fmt.Errorf("wrapped: %w", err)) != tc.retry || Rejected(err) != tc.retry || strings.Contains(err.Error(), "private") || strings.Contains(err.Error(), "fake-token") {
			t.Errorf("%v: %v", tc, err)
		}
	}
}

func TestMedia(t *testing.T) {
	// telegram.New uses the default transport. Keep this test serial.
	old := http.DefaultTransport
	defer func() { http.DefaultTransport = old }()
	http.DefaultTransport = transport(func(r *http.Request) (*http.Response, error) {
		switch r.URL.Path {
		case "/botfake-token/getFile":
			var args map[string]string
			if err := json.NewDecoder(r.Body).Decode(&args); err != nil {
				t.Fatal(err)
			}
			return response(200, fmt.Sprintf(`{"ok":true,"result":{"file_path":%q}}`, args["file_id"]))
		case "/file/botfake-token/pic":
			return response(200, "\x89PNG\r\n\x1a\n")
		case "/file/botfake-token/speech":
			return response(200, "sound")
		case "/v1/speech-to-text":
			return response(200, `{"text":"words"}`)
		default:
			t.Fatal("unexpected media request")
			return nil, nil
		}
	})
	c := client(t, nil)
	for _, field := range []string{`"photo":[{"width":4,"height":2,"file_id":"pic"},{"width":2,"height":2,"file_id":"small"}]`, `"document":{"file_name":"test.PNG","file_id":"pic"}`, `"audio":{"file_id":"speech"}`, `"voice":{"file_id":"speech"}`, `"document":{"file_name":"test.txt","file_id":"other"}`} {
		raw := `{"message_id":9,"date":123,"from":{"id":11,"is_bot":false},"chat":{"type":"private","id":11},"caption":"note",` + field + `}`
		u := c.parse(map[string]json.RawMessage{"update_id": nil, "message": []byte(raw)})
		msg, err := c.Prepare(t.Context(), u)
		switch {
		case strings.Contains(field, "other"):
			if !u.Unsupported || err == nil {
				t.Fatal(u)
			}
		case strings.Contains(field, "speech"):
			if err != nil || msg.Text != "note\nwords" {
				t.Fatal(msg, err)
			}
		default:
			if err != nil || msg.Text != "note" || len(msg.Photos) != 1 || msg.Photos[0].MIME != "image/png" {
				t.Fatal(msg, err)
			}
		}
	}
}

func TestPollConflict(t *testing.T) {
	const conflict = `{"ok":false,"error_code":409,"description":"private"}`
	for _, tc := range []struct {
		status   int
		body     string
		conflict bool
	}{
		{409, "", true},
		{200, conflict, true},
		{400, conflict, true},
		{400, `{"ok":false,"error_code":400}`, false},
	} {
		c := client(t, func(*http.Request) (*http.Response, error) { return response(tc.status, tc.body) })
		if _, err := c.Poll(t.Context(), 0); err == nil || errors.Is(err, ErrConflict) != tc.conflict || Retryable(err) {
			t.Errorf("poll HTTP %d: %v", tc.status, err)
		}
		if _, err := c.Send(t.Context(), "member", "hi", nil); err == nil || errors.Is(err, ErrConflict) {
			t.Errorf("send HTTP %d: %v", tc.status, err)
		}
	}
}

func TestRejected(t *testing.T) {
	for _, tc := range []struct {
		status   int
		body     string
		rejected bool
	}{
		{400, `{"ok":false,"error_code":400,"description":"private"}`, true},
		{403, `{"ok":false,"error_code":403}`, true},
		{200, `{"ok":false,"error_code":403}`, true},
		{400, `{"error_code":400}`, false},
		{403, `{"ok":false,"error_code":400}`, false},
		{400, `{"ok":false,"error_code":400,"result":{"message_id":1}}`, false},
		{502, `{"ok":false,"error_code":400}`, false},
		{200, `{"ok":true,"result":`, false},
	} {
		c := client(t, func(*http.Request) (*http.Response, error) { return response(tc.status, tc.body) })
		_, err := c.Send(t.Context(), "member", "hi", nil)
		if err == nil || Rejected(fmt.Errorf("wrapped: %w", err)) != tc.rejected || Retryable(err) || strings.Contains(err.Error(), "private") {
			t.Errorf("%d: %v", tc.status, err)
		}
	}
}

func TestPrepareRetry(t *testing.T) {
	old := http.DefaultTransport
	defer func() { http.DefaultTransport = old }()
	for _, status := range []int{403, 429, 503, 504, 0} {
		http.DefaultTransport = transport(func(*http.Request) (*http.Response, error) {
			if status == 0 {
				return nil, errors.New("private")
			}
			return response(status, "private")
		})
		_, err := client(t, nil).Prepare(t.Context(), Update{Actor: "member", PhotoID: "pic"})
		if err == nil || Retryable(err) != (status != 403) || strings.Contains(err.Error(), "private") || strings.Contains(err.Error(), "fake-token") {
			t.Errorf("%d: %v", status, err)
		}
	}
}
