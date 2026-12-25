package telegram

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
)

func fixture(t *testing.T, h http.HandlerFunc) *Client {
	t.Helper()
	s := httptest.NewServer(h)
	t.Cleanup(s.Close)
	c := New("test-token", "test-key")
	c.base = s.URL
	c.scribeURL = s.URL + "/scribe"
	return c
}

func TestPoll(t *testing.T) {
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		var args struct{ Offset, Timeout int64 }
		if r.Method != "POST" || r.URL.Path != "/bottest-token/getUpdates" || json.NewDecoder(r.Body).Decode(&args) != nil || args.Offset != 42 || args.Timeout != 30 {
			t.Error("bad poll")
		}
		fmt.Fprint(w, `{"ok":true,"result":[
 {"update_id":42,"message":{"chat":{"type":"private","id":5000000000},"from":{"id":9},"message_id":10,"reply_to_message":{"message_id":6},"media_group_id":"a","photo":[{"width":100,"height":80,"file_id":"full"},{"width":10,"height":8,"file_id":"small"}],"caption":"/chief Hi"}},
 {"update_id":43,"message":{"chat":{"type":"group","id":-5},"text":"test"}},
 {"update_id":44,"channel_post":{"chat":{"type":"private"},"text":"/chief"}},
 {"update_id":45,"message":{"chat":{"type":"private"},"document":{"file_id":"x"},"caption":"/therapy"}},
 {"update_id":46,"message":{"chat":{"type":"private"},"voice":{"file_id":"v"}}}
 ]}`)
	})
	got, err := c.Poll(t.Context(), 42)
	want := []Update{
		{ID: 42, Private: true, Chat: 5000000000, Sender: 9, Message: 10, ReplyTo: 6, Album: "a", PhotoID: "full", Text: "/chief Hi"},
		{ID: 43, Chat: -5, Text: "test"},
		{ID: 44, Unsupported: true},
		{ID: 45, Private: true, Unsupported: true, Text: "/therapy"},
		{ID: 46, Private: true, VoiceID: "v"},
	}
	if err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("%+v %v", got, err)
	}
}

func TestSend(t *testing.T) {
	const text = "*hello* <world> & привет"
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		var args map[string]any
		if r.URL.Path != "/bottest-token/sendMessage" || json.NewDecoder(r.Body).Decode(&args) != nil || args["chat_id"] != float64(12) || args["text"] != text || args["parse_mode"] != nil {
			t.Error("bad plain message")
		}
		fmt.Fprint(w, `{"ok":true,"result":{"message_id":91}}`)
	})
	if id, err := c.Send(t.Context(), 12, text); err != nil || id != 91 {
		t.Fatalf("%d %v", id, err)
	}
}

func TestPrepare(t *testing.T) {
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/scribe" && r.Header.Get("xi-api-key") != "" {
			t.Error("key leaked")
		}
		switch r.URL.Path {
		case "/bottest-token/getFile":
			var args map[string]string
			if json.NewDecoder(r.Body).Decode(&args) != nil {
				t.Error("invalid file request")
			}
			fmt.Fprintf(w, `{"ok":true,"result":{"file_path":"files/%s"}}`, args["file_id"])
		case "/file/bottest-token/files/one", "/file/bottest-token/files/two", "/file/bottest-token/files/audio":
			if r.Method != "GET" {
				t.Error("expected GET")
			}
			fmt.Fprint(w, strings.TrimPrefix(r.URL.Path, "/file/bottest-token/files/"))
		case "/scribe":
			if r.Header.Get("xi-api-key") != "test-key" || r.FormValue("model_id") != "scribe_v3" || r.FormValue("language_code") != "" {
				t.Error("bad transcription request")
			}
			f, h, err := r.FormFile("file")
			if err != nil {
				t.Error(err)
				return
			}
			defer f.Close()
			b, err := io.ReadAll(f)
			if err != nil || string(b) != "audio" || h.Filename != "voice.ogg" {
				t.Error("bad audio")
			}
			fmt.Fprint(w, `{"text":"Hello мир"}`)
		default:
			t.Error("unexpected endpoint")
		}
	})
	m, err := c.Prepare(t.Context(), []Update{{PhotoID: "one", Text: "caption"}, {PhotoID: "two"}, {VoiceID: "audio", Text: "note"}})
	if err != nil || m.Text != "caption\nnote\nHello мир" || len(m.Photos) != 2 || string(m.Photos[0].Data) != "one" || string(m.Photos[1].Data) != "two" || m.Photos[0].MIME != "image/jpeg" || m.Photos[0].Name == m.Photos[1].Name {
		t.Fatalf("%+v %v", m, err)
	}
}

func TestBoundedDownload(t *testing.T) {
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/bottest-token/getFile" {
			fmt.Fprint(w, `{"ok":true,"result":{"file_path":"photo"}}`)
			return
		}
		w.(http.Flusher).Flush()
		fmt.Fprint(w, "12345")
	})
	if _, err := c.download(t.Context(), "p", 4); err == nil {
		t.Fatal("accepted oversized chunked body")
	}
}

func TestSafeErrors(t *testing.T) {
	for _, status := range []int{200, 307, 403} {
		c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/private" {
				t.Error("followed redirect")
			}
			w.Header().Set("Location", "/private")
			w.WriteHeader(status)
			fmt.Fprint(w, `{"ok":false,"description":"private test-token test-key"}`)
		})
		_, err := c.Send(t.Context(), 1, "private")
		checkSafe(t, err)
	}
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) { t.Error("unexpected request") })
	c.base += "\n"
	_, err := c.Poll(t.Context(), 0)
	checkSafe(t, err)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := c.Prepare(ctx, []Update{{VoiceID: "v"}}); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	c.scribeKey = ""
	_, err = c.Prepare(t.Context(), []Update{{VoiceID: "v"}})
	checkSafe(t, err)
}
func checkSafe(t *testing.T, err error) {
	t.Helper()
	if err == nil || strings.Contains(err.Error(), "private") || strings.Contains(err.Error(), "test-token") || strings.Contains(err.Error(), "test-key") {
		t.Fatalf("missing or unsafe error: %v", err)
	}
}

func TestRetryRejectedChunkOnly(t *testing.T) {
	var requests []string
	c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Text string }
		json.NewDecoder(r.Body).Decode(&body)
		requests = append(requests, body.Text)
		switch len(requests) {
		case 2:
			w.WriteHeader(429)
			fmt.Fprint(w, `{"ok":false,"error_code":429,"parameters":{"retry_after":1}}`)
		case 4:
			w.WriteHeader(502)
		default:
			fmt.Fprint(w, `{"ok":true,"result":{"message_id":91}}`)
		}
	})
	for _, part := range []string{"first", "second"} {
		if _, err := c.Send(t.Context(), 1, part); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := c.Send(t.Context(), 1, "uncertain"); err == nil {
		t.Fatal("ambiguous gateway failure retried")
	}
	if strings.Join(requests, ",") != "first,second,second,uncertain" {
		t.Fatal(requests)
	}
}

func TestSendRetryClassification(t *testing.T) {
	for _, code := range []int{500, 502, 503, 504} {
		c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(code)
			fmt.Fprintf(w, `{"ok":false,"error_code":%d}`, code)
		})
		_, err := c.sendOnce(t.Context(), 1, "chunk")
		var retry *retryable
		if err == nil || errors.As(err, &retry) != (code == 500 || code == 503) {
			t.Fatalf("HTTP %d: %v", code, err)
		}
	}
	c := New("test-token", "")
	c.http.Transport = &http.Transport{DialContext: func(context.Context, string, string) (net.Conn, error) {
		return nil, &net.OpError{Op: "dial", Err: errors.New("private")}
	}}
	_, err := c.sendOnce(t.Context(), 1, "chunk")
	var retry *retryable
	if !errors.As(err, &retry) {
		t.Fatal("failed dial should retry")
	}
	checkSafe(t, err)
}

func TestTemporaryMedia(t *testing.T) {
	for _, tc := range []struct {
		endpoint  string
		status    int
		body      string
		temporary bool
	}{
		{"/bottest-token/getFile", 429, "private", true},
		{"/bottest-token/getFile", 200, `{"ok":false,"error_code":503,"description":"private"}`, true},
		{"/bottest-token/getFile", 400, "private", false},
		{"/file/bottest-token/audio", 502, "private", true},
		{"/file/bottest-token/audio", 200, "", true},
		{"/file/bottest-token/audio", 404, "private", false},
		{"/scribe", 504, "private", true},
		{"/scribe", 401, "private", false},
	} {
		c := fixture(t, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == tc.endpoint {
				w.WriteHeader(tc.status)
				fmt.Fprint(w, tc.body)
				return
			}
			switch r.URL.Path {
			case "/bottest-token/getFile":
				fmt.Fprint(w, `{"ok":true,"result":{"file_path":"audio"}}`)
			case "/file/bottest-token/audio":
				fmt.Fprint(w, "sound")
			default:
				t.Error("unexpected request")
			}
		})
		_, err := c.Prepare(t.Context(), []Update{{VoiceID: "voice"}})
		checkSafe(t, err)
		if TemporaryMedia(fmt.Errorf("wrapped: %w", err)) != tc.temporary {
			t.Errorf("%s %d: %v", tc.endpoint, tc.status, err)
		}
	}
}
