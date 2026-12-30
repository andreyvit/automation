package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/andreyvit/automation/server/internal/bridge"
)

type diagnosticClient struct {
	fakeClient
	reply string
}

func (c *diagnosticClient) Submit(ctx context.Context, m bridge.Message) (string, error) {
	if c.reply == "" {
		return "", errors.New("unavailable at https://transport.invalid")
	}
	return c.fakeClient.Submit(ctx, m)
}

func (c *diagnosticClient) Wait(context.Context, string, string, bridge.Progress) (bridge.Result, error) {
	return bridge.Result{Status: "completed", Text: c.reply, OpenURL: "demo://handoff", Link: "private-link"}, nil
}

func TestVerbatimDiagnostics(t *testing.T) {
	const path = "/v1/mobile/bots/planner/"
	const header = "$mobile-voice-message 2026-12-25T12:35+04:00\n\n<voice_context>playback-marker</voice_context>\n"
	body := "  Я включаю запись.\n" + strings.Repeat("Продолжаю. ", 3000) + "Конец 2026.\n"
	for _, stage := range []string{"dispatch_unavailable", "completed"} {
		t.Run(stage, func(t *testing.T) {
			a := setup(t)
			if err := a.Diagnostics(t.TempDir()); err != nil {
				t.Fatal(err)
			}
			c := &diagnosticClient{}
			if stage == "completed" {
				c.reply = "base64 password https://text.invalid\n" + body
			}
			a.client = c
			a.Mint()
			token, _, _, _ := a.redeem(a.code, "one")
			data, err := json.Marshal(map[string]string{"commandId": "c", "messageId": "m", "text": header + body})
			if err != nil {
				t.Fatal(err)
			}
			w := request(a, "POST", path+"messages", string(data), token)
			if stage == "completed" {
				if w.Code != 200 {
					t.Fatal(w.Code)
				}
				run := decode(t, w.Body.String())["runId"].(string)
				if got := request(a, "GET", path+"runs/"+run, "", token).Code; got != 200 {
					t.Fatal(got)
				}
			} else if w.Code != 503 {
				t.Fatal(w.Code)
			}
			if info, err := os.Stat(a.dir); err != nil || info.Mode().Perm() != 0700 {
				t.Fatal("diagnostic directory permissions", err)
			}
			files, err := os.ReadDir(a.dir)
			if err != nil || len(files) != 2 {
				t.Fatal("expected submission and outcome", len(files), err)
			}
			want := map[string]string{"submit": body, stage: c.reply}
			for _, file := range files {
				if info, err := file.Info(); err != nil || info.Mode().Perm() != 0600 {
					t.Fatal("diagnostic file permissions", err)
				}
				raw, err := os.ReadFile(filepath.Join(a.dir, file.Name()))
				if err != nil {
					t.Fatal(err)
				}
				for _, excluded := range []string{token, a.bundle.JevKey, a.bundle.ElevenLabsKey, "transport.invalid", "demo://handoff", "private-link", "playback-marker", "$mobile-voice-message"} {
					if excluded != "" && strings.Contains(string(raw), excluded) {
						t.Fatal("non-text data in diagnostics")
					}
				}
				var d diagnostic
				if err := json.Unmarshal(raw, &d); err != nil {
					t.Fatal(err)
				}
				if text, ok := want[d.Stage]; !ok || d.Text != text {
					t.Errorf("%s: got %d bytes, want %d verbatim", d.Stage, len(d.Text), len(text))
				}
				delete(want, d.Stage)
			}
		})
	}
}
