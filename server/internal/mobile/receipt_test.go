package mobile

import (
	"bytes"
	"context"
	"encoding/base64"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	bolt "go.etcd.io/bbolt"
)

type receiptClient struct {
	fakeClient
	err error
}

func (c *receiptClient) Submit(ctx context.Context, m bridge.Message) (string, error) {
	id, _ := c.fakeClient.Submit(ctx, m)
	if c.err != nil {
		return "", fmt.Errorf("submit: %w", c.err)
	}
	return id, nil
}

const receiptPath = "/v1/mobile/bots/planner/messages"
const receiptBody = `{"commandId":"c","messageId":"m","text":"hello"}`

func TestAcceptedReceipt(t *testing.T) {
	for _, photo := range []bool{false, true} {
		t.Run(fmt.Sprintf("photo=%v", photo), func(t *testing.T) {
			a := setup(t)
			c := &receiptClient{}
			a.client = c
			a.Mint()
			token, _, _, _ := a.redeem(a.code, "one")
			body := receiptBody
			if photo {
				var b bytes.Buffer
				if err := jpeg.Encode(&b, image.NewGray(image.Rect(0, 0, 2, 2)), nil); err != nil {
					t.Fatal(err)
				}
				body = strings.TrimSuffix(body, "}") + `,"imageJPEGBase64":"` + base64.StdEncoding.EncodeToString(b.Bytes()) + `"}`
			}
			post := func(header string, status int, code string) map[string]any {
				t.Helper()
				r := httptest.NewRequest("POST", receiptPath, strings.NewReader(body))
				r.Header.Set("Authorization", "Bearer "+token)
				if header != "" {
					r.Header.Set("X-Mobile-Accepted-Receipt", header)
				}
				w := httptest.NewRecorder()
				a.Handler().ServeHTTP(w, r)
				d := decode(t, w.Body.String())
				if w.Code != status || code != "" && d["error"].(map[string]any)["code"] != code {
					t.Fatalf("got %d %s", w.Code, w.Body)
				}
				return d
			}
			c.err = context.DeadlineExceeded
			post("1", 503, "dispatch_unavailable")
			c.err = bridge.ErrDispatchRejected
			post("", 503, "dispatch_unavailable")
			post("1", 503, "dispatch_rejected")
			c.err = bridge.ErrAcceptedWithoutRun
			post("", 503, "dispatch_unavailable")
			post("0", 503, "dispatch_unavailable")
			accepted := post("1", 202, "")
			want := bridge.HistoryID("private-planner", bridge.CommandKey(c.sent[0].ID))
			if len(accepted) != 2 || accepted["accepted"] != true || accepted["userMessageId"] != want {
				t.Fatal(accepted)
			}
			c.err = nil
			recovered := post("1", 200, "")
			if recovered["userMessageId"] != want || recovered["runId"] == nil || recovered["queued"] != false {
				t.Fatal(recovered)
			}
			count := len(c.sent)
			if post("", 200, "")["runId"] != recovered["runId"] || len(c.sent) != count {
				t.Fatal("run receipt was not cached")
			}
			for _, m := range c.sent {
				if m.ID != c.sent[0].ID || (len(m.Photos) == 1) != photo {
					t.Fatal("changed submission")
				}
			}
		})
	}
}

func TestAcceptedPageEvent(t *testing.T) {
	a := setup(t)
	a.chiefRoute = "chief-thread"
	c := &receiptClient{err: context.DeadlineExceeded}
	a.client = c
	if err := a.db.Update(func(tx *bolt.Tx) error { return queueTestPageEvent(tx, "seen") }); err != nil {
		t.Fatal(err)
	}
	if ok, err := a.submitPageEvent(t.Context()); ok || err == nil {
		t.Fatal(ok, err)
	}
	c.err = bridge.ErrAcceptedWithoutRun
	if ok, err := a.submitPageEvent(t.Context()); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if ok, err := a.submitPageEvent(t.Context()); ok || err != nil || len(c.sent) != 2 || c.sent[0].ID != c.sent[1].ID {
		t.Fatal(ok, err)
	}
}

type deadlineWriter struct {
	*httptest.ResponseRecorder
	read   time.Time
	writes []time.Time
}

func (w *deadlineWriter) SetReadDeadline(d time.Time) error { w.read = d; return nil }
func (w *deadlineWriter) SetWriteDeadline(d time.Time) error {
	w.writes = append(w.writes, d)
	return nil
}

func TestSubmitReadTimeout(t *testing.T) {
	a := setup(t)
	c := &fakeClient{}
	a.client = c
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	for _, prefix := range []string{`{"commandId":`, receiptBody} {
		body := io.MultiReader(strings.NewReader(prefix), iotest.ErrReader(os.ErrDeadlineExceeded))
		r := httptest.NewRequest("POST", receiptPath, body)
		r.Header.Set("Authorization", "Bearer "+token)
		w := &deadlineWriter{ResponseRecorder: httptest.NewRecorder()}
		start := time.Now()
		a.Handler().ServeHTTP(w, r)
		if w.Code != 408 || decode(t, w.Body.String())["error"].(map[string]any)["code"] != "request_timeout" {
			t.Fatal(w.Code, w.Body)
		}
		if w.read.Before(start.Add(time.Minute)) || len(w.writes) != 2 || !w.writes[0].After(w.read) || w.writes[1].Before(start.Add(30*time.Second)) {
			t.Fatal(w.read, w.writes)
		}
	}
	for _, body := range []string{"{", receiptBody + "{}", receiptBody + strings.Repeat(" ", int(maxMessageBody))} {
		if w := request(a, "POST", receiptPath, body, token); w.Code != 422 {
			t.Fatal(w.Code, w.Body)
		}
	}
	if len(c.sent) != 0 {
		t.Fatal("dispatched invalid body")
	}
}

type disconnectClient struct {
	fakeClient
	disconnect context.CancelFunc
	t          *testing.T
}

func (c *disconnectClient) Submit(ctx context.Context, m bridge.Message) (string, error) {
	c.disconnect()
	deadline, ok := ctx.Deadline()
	if !ok || time.Until(deadline) <= 0 || time.Until(deadline) > 20*time.Second || ctx.Err() != nil {
		c.t.Fatalf("dispatch context after disconnect: deadline %v, error %v", deadline, ctx.Err())
	}
	return c.fakeClient.Submit(ctx, m)
}

func TestSubmitAfterDisconnect(t *testing.T) {
	a := setup(t)
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	c := &disconnectClient{disconnect: cancel, t: t}
	a.client = c
	r := httptest.NewRequestWithContext(ctx, "POST", receiptPath, strings.NewReader(receiptBody))
	r.Header.Set("Authorization", "Bearer "+token)
	lost := httptest.NewRecorder()
	a.Handler().ServeHTTP(lost, r)
	if ctx.Err() == nil || len(c.sent) != 1 || lost.Code != 200 {
		t.Fatal(ctx.Err(), len(c.sent), lost.Code)
	}
	replay := request(a, "POST", receiptPath, receiptBody, token)
	if replay.Code != 200 || replay.Body.String() != lost.Body.String() || len(c.sent) != 1 {
		t.Fatal("retry did not recover the saved receipt", replay.Code, len(c.sent))
	}
}
