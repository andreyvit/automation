package t3

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

type fixture struct {
	t                          *testing.T
	client                     *Client
	mu                         sync.Mutex
	jwk                        string
	seen                       map[string]bool
	proofs, requests, forms    []object
	renewals, uploads, version atomic.Int32
	expire, deny, changeHost   atomic.Bool
	rpc                        func(*wire)
	bounded                    atomic.Pointer[projection]
	boundedSequence            atomic.Int64
	boundedReads               atomic.Int32
}

func setup(t *testing.T, rpc func(*wire)) *fixture {
	t.Helper()
	f := &fixture{t: t, seen: make(map[string]bool), rpc: rpc}
	f.version.Store(2)
	server := httptest.NewServer(f)
	t.Cleanup(server.Close)
	var err error
	f.client, err = New(server.URL+"/", filepath.Join(t.TempDir(), "private", "session"))
	if err != nil {
		t.Fatal(err)
	}
	if err = f.client.Pair(t.Context(), "fixture-pair"); err != nil {
		t.Fatal(err)
	}
	return f
}

func (f *fixture) verify(r *http.Request, proof, token string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	t := f.t
	decode := func(s string) []byte { data, _ := base64.RawURLEncoding.DecodeString(s); return data }
	parts := strings.Split(proof, ".")
	if len(parts) != 3 {
		t.Error("missing proof")
		return
	}
	var header struct {
		Typ, Alg string
		JWK      struct{ Kty, Crv, X, Y string }
	}
	var body struct {
		Htm, Htu, Jti, Ath string
		Iat                int64
	}
	if json.Unmarshal(decode(parts[0]), &header) != nil || json.Unmarshal(decode(parts[1]), &body) != nil || header.Typ != "dpop+jwt" || header.Alg != "ES256" || header.JWK.Kty != "EC" || header.JWK.Crv != "P-256" {
		t.Error("invalid proof")
		return
	}
	if f.jwk != "" && f.jwk != parts[0] {
		t.Error("proof key changed")
	}
	f.jwk = parts[0]
	u := "http://" + r.Host + r.URL.Path
	var ath string
	if token != "" {
		h := sha256.Sum256([]byte(token))
		ath = base64.RawURLEncoding.EncodeToString(h[:])
	}
	if body.Htm != r.Method || body.Htu != u || body.Jti == "" || f.seen[body.Jti] || body.Ath != ath || time.Since(time.Unix(body.Iat, 0)).Abs() > time.Minute {
		t.Error("invalid proof claims")
	}
	f.seen[body.Jti] = true
	pub := &ecdsa.PublicKey{Curve: elliptic.P256(), X: new(big.Int).SetBytes(decode(header.JWK.X)), Y: new(big.Int).SetBytes(decode(header.JWK.Y))}
	sig := decode(parts[2])
	h := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if len(sig) != 64 || !ecdsa.Verify(pub, h[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Error("bad signature")
	}
	f.proofs = append(f.proofs, object{"proof": proof, "url": u, "method": r.Method, "expectedAccessToken": token, "nowEpochSeconds": time.Now().Unix()})
}

func (f *fixture) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	t := f.t
	send := func(v object) {
		if err := json.NewEncoder(w).Encode(v); err != nil {
			t.Error(err)
		}
	}
	switch r.URL.Path {
	case "/.well-known/t3/environment":
		env := "fixture"
		if f.changeHost.Load() {
			env = "other"
		}
		send(object{"environmentId": env, "orchestrationProtocolVersion": f.version.Load(), "capabilities": object{"accessTokenRenewal": true, "attachmentUploads": true}})
	case "/oauth/token":
		f.verify(r, r.Header.Get("DPoP"), "")
		if r.Method != "POST" || r.ParseForm() != nil || r.PostForm.Get("grant_type") != "urn:ietf:params:oauth:grant-type:token-exchange" || r.PostForm.Get("requested_token_type") != accessType {
			t.Error("invalid grant")
		}
		form := object{}
		for k := range r.PostForm {
			form[k] = r.PostForm.Get(k)
		}
		f.mu.Lock()
		f.forms = append(f.forms, form)
		f.mu.Unlock()
		token := "fixture-access"
		switch form["subject_token_type"] {
		case bootstrapType:
			if form["subject_token"] != "fixture-pair" || form["scope"] != scopes {
				t.Error("invalid pairing grant")
			}
		case accessType:
			if form["subject_token"] != "fixture-access" || form["scope"] != nil {
				t.Error("invalid renewal grant")
			}
			f.renewals.Add(1)
			token = "fixture-renewed"
		default:
			t.Error("unexpected token type")
		}
		if f.deny.Load() {
			http.Error(w, "private fixture-access", 401)
			return
		}
		send(object{"token_type": "DPoP", "issued_token_type": accessType, "access_token": token, "scope": scopes, "expires_in": 3600})
	case "/api/auth/websocket-ticket/rpc":
		token := "fixture-access"
		if f.renewals.Load() > 0 {
			token = "fixture-renewed"
		}
		f.verify(r, r.Header.Get("DPoP"), token)
		if r.Header.Get("Authorization") != "DPoP "+token {
			t.Error("bad authorization")
		}
		if f.expire.Swap(false) || f.deny.Load() {
			http.Error(w, "private fixture-access", 401)
			return
		}
		send(object{"ticket": "fixture-ticket"})
	case "/ws":
		q := r.URL.Query()
		if q.Get("orchestrationProtocol") != "2" || q.Get("wsTicket") != "fixture-ticket" {
			t.Error("bad upgrade")
		}
		f.verify(r, q.Get("dpop"), "fixture-ticket")
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
		defer cancel()
		wire := &wire{fixture: f, conn: conn, ctx: ctx}
		if f.rpc != nil {
			f.rpc(wire)
		} else {
			wire.expect("Ping")
			wire.send(object{"_tag": "Pong"})
		}
	case "/api/orchestration/threads/t/bounded":
		f.verify(r, r.Header.Get("DPoP"), "fixture-access")
		f.boundedReads.Add(1)
		send(object{"projection": f.bounded.Load(), "snapshotSequence": f.boundedSequence.Load()})
	case "/api/attachments/upload/slot.signature":
		b, err := io.ReadAll(r.Body)
		if err != nil || !bytes.Equal(b, []byte{0, 1, 2}) || r.Method != "POST" || r.Header.Get("Authorization") != "" || r.Header.Get("DPoP") != "" {
			t.Error("invalid upload")
		}
		f.uploads.Add(1)
		w.WriteHeader(204)
	default:
		t.Error("unexpected request")
		http.NotFound(w, r)
	}
}

type wire struct {
	*fixture
	ctx  context.Context
	conn *websocket.Conn
	id   string
}

func (w *wire) expect(tag string) object {
	var req struct {
		Tag           string `json:"_tag"`
		ID, RequestID string
		Payload       object
		Headers       [][]string
		RPC           string `json:"tag"`
	}
	if err := wsjson.Read(w.ctx, w.conn, &req); err != nil {
		w.t.Error("expected " + tag)
		return nil
	}
	if req.Tag == "Request" {
		if req.ID == "" || req.RPC != tag || req.Headers == nil {
			w.t.Errorf("expected RPC %s, got %s", tag, req.RPC)
		}
		w.id = req.ID
		w.mu.Lock()
		w.requests = append(w.requests, object{"tag": tag, "payload": req.Payload})
		w.mu.Unlock()
	} else if req.Tag != tag || (tag == "Ack" && req.RequestID != w.id) {
		w.t.Error("invalid control frame")
	}
	return req.Payload
}
func (w *wire) send(v object) {
	if wsjson.Write(w.ctx, w.conn, v) != nil {
		w.t.Error("write failed")
	}
}
func (w *wire) success(v object) {
	w.send(object{"_tag": "Exit", "requestId": w.id, "exit": object{"_tag": "Success", "value": v}})
}
func (w *wire) chunk(items ...object) {
	w.send(object{"_tag": "Chunk", "requestId": w.id, "values": items})
}

func TestRenewalAndPinning(t *testing.T) {
	f := setup(t, nil)
	if f.client.PairedEnvironment() != "fixture" {
		t.Fatal("missing local environment pin")
	}
	c := f.client
	info, err := os.Stat(c.file)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("session permissions")
	}
	data, err := os.ReadFile(c.file)
	var s session
	if err != nil || bytes.Contains(data, []byte("fixture-pair")) || json.Unmarshal(data, &s) != nil {
		t.Fatal("bad session")
	}
	s.Expiry = time.Now().Add(-time.Hour)
	if err = c.save(s); err != nil {
		t.Fatal(err)
	}
	c, err = New(c.base, c.file)
	if err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for range 3 {
		wg.Go(func() {
			if err := c.Check(t.Context()); err != nil {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	if f.renewals.Load() != 1 {
		t.Fatal("did not serialize renewal")
	}
	f.changeHost.Store(true)
	if !errors.Is(c.Check(t.Context()), ErrAuth) {
		t.Error("accepted changed environment")
	}
	f.version.Store(3)
	if !errors.Is(c.Check(t.Context()), ErrProtocol) {
		t.Error("accepted incompatible protocol")
	}
}

func TestCredentialErrors(t *testing.T) {
	f := setup(t, nil)
	f.deny.Store(true)
	err := f.client.Check(t.Context())
	if !errors.Is(err, ErrAuth) || strings.Contains(err.Error(), "fixture-access") {
		t.Error("unclassified or unsafe error")
	}
	if _, err := New("http://example.invalid", "session"); err == nil {
		t.Error("plaintext remote")
	}
}

func runRecord(id, status string) object {
	return object{"id": id, "threadId": "thread", "userMessageId": "message", "status": status}
}
func state(runs ...object) object {
	if runs == nil {
		runs = []object{}
	}
	return object{"thread": object{"id": "thread"}, "runs": runs, "turnItems": []object{}}
}
func snapshot(p object) object {
	return object{"kind": "snapshot", "projection": p, "snapshotSequence": 7}
}
func answer(id, text string, ordinal int) object {
	return object{"threadId": "thread", "runId": id, "type": "assistant_message", "phase": "final_answer", "text": text, "status": "completed", "ordinal": ordinal, "streaming": false}
}

func TestReplayAndWait(t *testing.T) {
	var n atomic.Int32
	var messageID atomic.Value
	accepted := func() object {
		r := runRecord("run", "queued")
		r["userMessageId"] = messageID.Load()
		return state(r)
	}
	f := setup(t, func(w *wire) {
		switch n.Add(1) {
		case 1:
			w.expect("orchestration.getThreadProjection")
			w.success(state())
			w.expect("attachments.createUploadUrl")
			w.success(object{"attachmentId": "pending-00000000-0000-4000-a000-000000000000", "relativeUrl": "/api/attachments/upload/slot.signature"})
			p := w.expect("orchestration.dispatchCommand")
			if p["commandId"] != p["messageId"] || p["threadId"] != "thread" || p["createdBy"] != "user" || p["dispatchMode"].(object)["type"] != "queue_after_active" || p["attachments"].([]any)[0].(object)["id"] != "pending-00000000-0000-4000-a000-000000000000" {
				t.Error("wrong dispatch")
			}
			messageID.Store(p["messageId"])
			// Simulate commit followed by disconnection before the receipt.
		case 2:
			w.expect("orchestration.getThreadProjection")
			w.success(accepted())
		case 3:
			w.expect("orchestration.subscribeThread")
			w.chunk(snapshot(accepted()))
			w.expect("Ack")
			w.send(object{"_tag": "Pong"})
			event := func(id string) object {
				return object{"kind": "event", "event": object{"threadId": "thread", "type": "run.updated", "runId": id, "payload": runRecord(id, "completed")}}
			}
			w.chunk(event("schedule"))
			w.expect("Ack")
			w.chunk(event("run"))
			w.expect("orchestration.getThreadProjection")
			p := state(runRecord("run", "completed"), runRecord("schedule", "completed"))
			progress := answer("run", "progress", 4)
			progress["phase"] = "commentary"
			nested := answer("run", "child", 5)
			nested["parentItemId"] = "nested"
			p["turnItems"] = []object{answer("run", "right", 2), progress, nested, answer("schedule", "wrong", 6)}
			w.success(p)
		default:
			t.Error("unexpected retry")
		}
	})
	f.expire.Store(true)
	msg := bridge.Message{Thread: "thread", ID: "input", Photos: []bridge.Photo{{Name: "photo.jpg", MIME: "image/jpeg", Data: []byte{0, 1, 2}}}}
	if _, err := f.client.Submit(t.Context(), msg); !errors.Is(err, ErrTransport) {
		t.Fatalf("lost ACK: %v", err)
	}
	restarted, err := New(f.client.base, f.client.file)
	if err != nil {
		t.Fatal(err)
	}
	id, err := restarted.Submit(t.Context(), msg)
	if id != "run" || err != nil || f.uploads.Load() != 1 {
		t.Fatalf("replay: %v", err)
	}
	result, err := restarted.Wait(t.Context(), msg.Thread, id, nil)
	if err != nil || result.Status != "completed" || result.Text != "right" || result.Link != "t3-thread://v2/fixture/thread" {
		t.Fatalf("wait: %+v, %v", result, err)
	}
	f.contract(t)
}

// Optional offline check against a local T3 checkout. Pass only synthetic
// fixture inputs over stdin. No server, user profile, or provider is started.
func (f *fixture) contract(t *testing.T) {
	root := os.Getenv("T3_SOURCE")
	if root == "" {
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	data, err := json.Marshal(object{"proofs": f.proofs, "requests": f.requests, "forms": f.forms})
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("node", "--input-type=module", "-e", `
import {readFileSync} from 'node:fs';
import {WsRpcGroup} from './src/rpc.ts';
import {AuthTokenExchangeRequest} from './src/auth.ts';
import {verifyDpopProof} from '../shared/src/dpop.ts';
import * as Schema from 'effect/Schema';
const {proofs,requests,forms}=JSON.parse(readFileSync(0,'utf8'));
let expectedThumbprint;
for (const input of proofs) {
  const result=verifyDpopProof({...input,expectedThumbprint});
  if (!result.ok) throw Error(result.code);
  expectedThumbprint=result.thumbprint;
}
for (const form of forms) Schema.decodeUnknownSync(AuthTokenExchangeRequest)(form);
for (const {tag,payload} of requests) Schema.decodeUnknownSync(WsRpcGroup.requests.get(tag).payloadSchema)(payload);
`)
	cmd.Dir = filepath.Join(root, "packages/contracts")
	cmd.Stdin = bytes.NewReader(data)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("T3 contract: %v %s", err, out)
	}
}

func TestSubmitStableBeforeCommit(t *testing.T) {
	var attempts atomic.Int32
	var first atomic.Value
	f := setup(t, func(w *wire) {
		w.expect("orchestration.getThreadProjection")
		w.success(state(runRecord("other", "running")))
		cmd := w.expect("orchestration.dispatchCommand")
		if attempts.Add(1) == 1 {
			first.Store(cmd["commandId"])
			return
		}
		if cmd["commandId"] != first.Load() || cmd["messageId"] != first.Load() || cmd["text"] != "hello" || len(cmd["attachments"].([]any)) != 0 {
			t.Error("unstable dispatch")
		}
		w.success(object{"sequence": 42})
		w.expect("orchestration.getThreadProjection")
		r := runRecord("target", "starting")
		r["userMessageId"] = cmd["messageId"]
		w.success(state(r, runRecord("other", "completed")))
	})
	msg := bridge.Message{ID: "stable", Thread: "thread", Text: "hello"}
	if _, err := f.client.Submit(t.Context(), msg); !errors.Is(err, ErrTransport) {
		t.Fatal(err)
	}
	id, err := f.client.Submit(t.Context(), msg)
	if err != nil || id != "target" {
		t.Fatalf("got %s, %v", id, err)
	}
}

func TestWaitSnapshotAndReconnect(t *testing.T) {
	for _, tc := range []struct{ status, want string }{
		{"completed", "completed"}, {"cancelled", "interrupted"}, {"interrupted", "interrupted"}, {"rolled_back", "interrupted"}, {"failed", "failed"}, {"waiting", "needs_input"},
	} {
		t.Run(tc.status, func(t *testing.T) {
			var connections atomic.Int32
			f := setup(t, func(w *wire) {
				w.expect("orchestration.subscribeThread")
				if connections.Add(1) == 1 {
					p := state(runRecord("target", "waiting"))
					p["nodes"] = []object{{"id": "n", "threadId": "thread", "runId": "other"}}
					p["runtimeRequests"] = []object{{"nodeId": "n", "status": "pending", "kind": "user_input"}}
					w.chunk(snapshot(p))
					w.expect("Ack")
					return
				}
				p := state(runRecord("target", tc.status))
				p["nodes"] = []object{{"id": "n", "threadId": "thread", "runId": "target"}}
				p["runtimeRequests"] = []object{{"nodeId": "n", "status": "pending", "kind": "permission"}}
				p["turnItems"] = []object{answer("other", "unrelated", 7)}
				w.chunk(snapshot(p))
			})
			if _, err := f.client.Wait(t.Context(), "thread", "target", nil); !errors.Is(err, ErrTransport) {
				t.Fatalf("disconnect: %v", err)
			}
			got, err := f.client.Wait(t.Context(), "thread", "target", nil)
			if err != nil || got.Status != tc.want || got.Text != "" || got.Link == "" {
				t.Fatalf("result %+v, %v", got, err)
			}
		})
	}
}

func TestWaitCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	closed := make(chan struct{})
	f := setup(t, func(w *wire) {
		defer close(closed)
		w.expect("orchestration.subscribeThread")
		w.chunk(snapshot(state(runRecord("run", "running"))))
		w.expect("Ack")
		cancel()
		if _, _, err := w.conn.Read(w.ctx); err == nil || w.ctx.Err() != nil {
			t.Error("socket did not close on cancellation")
		}
	})
	if _, err := f.client.Wait(ctx, "thread", "run", nil); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	<-closed
}

func TestFailClosed(t *testing.T) {
	for _, tc := range []struct {
		name  string
		want  error
		reply func(*wire)
	}{
		{"scope", ErrAuth, func(w *wire) {
			w.send(object{"_tag": "Exit", "requestId": w.id, "exit": object{"_tag": "Failure", "cause": []object{{"_tag": "Fail", "error": object{"_tag": "EnvironmentAuthorizationError", "message": "private"}}}}})
		}},
		{"wrong thread", ErrProtocol, func(w *wire) {
			p := state(runRecord("run", "completed"))
			p["thread"] = object{"id": "other"}
			w.chunk(snapshot(p))
		}},
		{"wrong run", ErrProtocol, func(w *wire) {
			w.chunk(snapshot(state(runRecord("other", "completed"))))
			w.expect("orchestration.getThreadProjection")
			w.success(state(runRecord("other", "completed")))
		}},
		{"wrong request", ErrProtocol, func(w *wire) { w.id = "wrong"; w.chunk(snapshot(state(runRecord("run", "completed")))) }},
		{"bad frame", ErrProtocol, func(w *wire) { w.send(object{"_tag": "Defect", "defect": "private"}) }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := setup(t, func(w *wire) { w.expect("orchestration.subscribeThread"); tc.reply(w) })
			_, err := f.client.Wait(t.Context(), "thread", "run", nil)
			if !errors.Is(err, tc.want) || strings.Contains(err.Error(), "private") {
				t.Fatal("wrong failure category or disclosure")
			}
		})
	}
}

func TestWaitInFlightEvent(t *testing.T) {
	f := setup(t, func(w *wire) {
		w.expect("orchestration.subscribeThread")
		sub := w.id
		w.chunk(snapshot(state(runRecord("run", "running"))))
		w.expect("Ack")
		w.chunk(object{"kind": "event", "event": object{
			"threadId": "thread", "type": "runtime-request.updated",
			"payload": object{"kind": "user_input", "status": "pending", "nodeId": "n"},
		}})
		w.expect("orchestration.getThreadProjection")
		// The question already resolved. The run settled while the read
		// response was being encoded. Both messages share a socket.
		w.send(object{"_tag": "Chunk", "requestId": sub, "values": []object{{
			"kind": "event", "event": object{"threadId": "thread", "type": "run.updated", "payload": runRecord("run", "completed")},
		}}})
		w.success(state(runRecord("run", "running")))
		w.id = sub
		w.expect("Ack")
		w.expect("orchestration.getThreadProjection")
		p := state(runRecord("run", "completed"))
		p["turnItems"] = []object{answer("run", "done", 1)}
		w.success(p)
	})
	got, err := f.client.Wait(t.Context(), "thread", "run", nil)
	if err != nil || got.Text != "done" {
		t.Fatalf("missed completion: %+v %v", got, err)
	}
}

func TestRejectExternalUpload(t *testing.T) {
	f := setup(t, func(w *wire) {
		w.expect("orchestration.getThreadProjection")
		w.success(state())
		w.expect("attachments.createUploadUrl")
		w.success(object{"relativeUrl": "//another.invalid/api/attachments/upload/slot.signature", "attachmentId": "pending-id"})
	})
	msg := bridge.Message{Thread: "thread", ID: "id", Photos: []bridge.Photo{{Name: "image.jpg", MIME: "image/jpeg", Data: []byte{1}}}}
	if _, err := f.client.Submit(t.Context(), msg); !errors.Is(err, ErrProtocol) {
		t.Fatal("unsafe upload target")
	}
}

func TestRecoverRunOutsideSnapshot(t *testing.T) {
	f := setup(t, func(w *wire) {
		w.expect("orchestration.subscribeThread")
		p := state(runRecord("later", "completed"))
		p["turnItems"] = []object{answer("later", "unrelated", 1)}
		w.chunk(snapshot(p))
		w.expect("orchestration.getThreadProjection")
		full := state(runRecord("run", "completed"), runRecord("later", "completed"))
		full["turnItems"] = []object{answer("run", "recovered", 1), answer("later", "unrelated", 2)}
		w.success(full)
	})
	r, err := f.client.Wait(t.Context(), "thread", "run", nil)
	if err != nil || r.Status != "completed" || r.Text != "recovered" || !strings.HasSuffix(r.Link, "/thread") {
		t.Fatal(r, err)
	}
}

func TestMobileSteer(t *testing.T) {
	var attempt atomic.Int32
	var original atomic.Value
	f := setup(t, func(w *wire) {
		cmd := w.expect("orchestration.dispatchCommand")
		if cmd["deliveryIntent"] != "steer" || cmd["explicitQueue"] != nil || cmd["dispatchMode"].(object)["type"] != "start_immediately" || cmd["creationSource"] != "mobile" {
			t.Error("unexpected steering policy")
		}
		n := attempt.Add(1)
		if n == 1 {
			original.Store(cmd["commandId"])
			return
		}
		if cmd["commandId"] != original.Load() {
			t.Error("unstable retry")
		}
		w.success(object{"sequence": 3})
		w.expect("orchestration.getThreadProjection")
		p := state(runRecord("active", "running"))
		if n == 2 {
			parked := runRecord("parked", "queued")
			parked["steerWhenReadyRunId"] = "active"
			parked["userMessageId"] = cmd["messageId"]
			p = state(runRecord("active", "starting"), parked)
		} else {
			p["turnItems"] = []object{{"type": "user_message", "threadId": "thread", "messageId": cmd["messageId"], "runId": "active"}}
		}
		w.success(p)
	})
	m := bridge.Message{Thread: "thread", ID: "mobile:test", Steer: true, Text: "follow up"}
	if _, err := f.client.Submit(t.Context(), m); !errors.Is(err, ErrTransport) {
		t.Fatal(err)
	}
	for range 2 {
		if id, err := f.client.Submit(t.Context(), m); id != "active" || err != nil {
			t.Fatal(id, err)
		}
	}
	f.contract(t)
}

func TestProgressReplay(t *testing.T) {
	message := func(id, phase string, n int) object {
		m := answer("run", "same", n)
		m["messageId"], m["phase"] = id, phase
		return m
	}
	first := message("a", "commentary", 1)
	second := message("b", "partial_answer", 2)
	async := message("c", "", 3)
	async["delivery"] = "async"
	unphased := message("d", "", 4)
	final := message("e", "final_answer", 5)
	final["text"] = "done"
	finished := state(runRecord("run", "completed"))
	finished["turnItems"] = []object{final, second, first, async, unphased}
	var attempts atomic.Int32
	live := make(chan struct{})
	f := setup(t, func(w *wire) {
		w.expect("orchestration.subscribeThread")
		if attempts.Add(1) > 1 {
			w.chunk(snapshot(finished))
			return
		}
		p := state(runRecord("run", "running"))
		p["turnItems"] = []object{first}
		w.chunk(snapshot(p))
		w.expect("Ack")
		event := func(m object) object {
			return object{"kind": "event", "event": object{"threadId": "thread", "runId": "run", "type": "turn-item.updated", "payload": m}}
		}
		for field, value := range (object{"threadId": "other", "runId": "other", "parentItemId": "child", "type": "reasoning", "streaming": true, "status": "running", "text": " ", "messageId": ""}) {
			m := message("bad", "commentary", 2)
			m[field] = value
			w.chunk(event(m))
			w.expect("Ack")
		}
		tool := message("tool", "commentary", 2)
		tool["type"] = "dynamic_tool"
		w.chunk(event(tool), event(first), event(second), event(async), event(unphased), event(final))
		w.expect("Ack")
		select {
		case <-live:
		case <-time.After(time.Second):
			t.Error("progress delayed until completion")
		}
		w.chunk(object{"kind": "event", "event": object{"threadId": "thread", "runId": "run", "type": "run.updated", "payload": runRecord("run", "completed")}})
		w.expect("orchestration.getThreadProjection")
		w.success(finished)
	})
	for attempt := range 2 {
		ids := ""
		result, err := f.client.Wait(t.Context(), "thread", "run", func(id, text string) {
			if text != "same" {
				t.Errorf("unexpected text %q", text)
			}
			ids += id
			if attempt == 0 && ids == "abcd" {
				close(live)
			}
		})
		if err != nil || ids != "abcd" || result.Text != "done" {
			t.Fatalf("attempt %d: %q %+v %v", attempt, ids, result, err)
		}
	}
}

func TestMobilePhotoSteerRecovery(t *testing.T) {
	var n atomic.Int32
	m := bridge.Message{Thread: "thread", ID: "mobile:photo", Steer: true, Text: "Photo attached.", Photos: []bridge.Photo{{Name: "photo.jpg", MIME: "image/jpeg", Data: []byte{0, 1, 2}}}}
	f := setup(t, func(w *wire) {
		w.expect("orchestration.getThreadProjection")
		p := state(runRecord("active", "running"))
		if n.Add(1) == 1 {
			w.success(p)
			w.expect("attachments.createUploadUrl")
			w.success(object{"attachmentId": "pending-00000000-0000-4000-a000-000000000000", "relativeUrl": "/api/attachments/upload/slot.signature"})
			c := w.expect("orchestration.dispatchCommand")
			if c["deliveryIntent"] != "steer" || c["messageId"] != bridge.CommandKey(m.ID) || len(c["attachments"].([]any)) != 1 || c["creationSource"] != "mobile" {
				t.Error("wrong photo dispatch")
			}
			return // lost receipt
		}
		p["turnItems"] = []object{{"type": "user_message", "threadId": "thread", "messageId": bridge.CommandKey(m.ID), "runId": "active"}}
		w.success(p)
	})
	if _, err := f.client.Submit(t.Context(), m); !errors.Is(err, ErrTransport) {
		t.Fatal(err)
	}
	if id, err := f.client.Submit(t.Context(), m); id != "active" || err != nil || f.uploads.Load() != 1 {
		t.Fatal(id, err)
	}
	f.contract(t)
}
