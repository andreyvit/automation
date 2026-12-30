package t3

import (
	"errors"
	"testing"

	"github.com/andreyvit/automation/server/internal/bridge"
)

func TestDispatchProof(t *testing.T) {
	for _, tc := range []struct {
		name          string
		sequence      any
		cause, marker error
	}{
		{"missing", nil, ErrProtocol, nil},
		{"zero", 0, ErrProtocol, nil},
		{"negative", -1, ErrProtocol, nil},
		{"fraction", 1.5, ErrProtocol, nil},
		{"dispatch rejected", nil, ErrRejected, bridge.ErrDispatchRejected},
		{"lost reply", nil, ErrTransport, nil},
		{"lookup rejected", 1, ErrRejected, bridge.ErrAcceptedWithoutRun},
		{"lookup disconnected", 2, ErrTransport, bridge.ErrAcceptedWithoutRun},
		{"aged out", 3, ErrProtocol, bridge.ErrAcceptedWithoutRun},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := setup(t, func(w *wire) {
				reject := func(tag string) {
					w.send(object{"_tag": "Exit", "requestId": w.id, "exit": object{"_tag": "Failure", "cause": []object{{"error": object{"_tag": tag}}}}})
				}
				w.expect("orchestration.dispatchCommand")
				switch tc.name {
				case "dispatch rejected":
					reject("OrchestrationV2DispatchCommandError")
					return
				case "lost reply":
					return
				case "missing":
					w.success(object{})
					return
				}
				w.success(object{"sequence": tc.sequence})
				if tc.marker != bridge.ErrAcceptedWithoutRun {
					return
				}
				w.expect("orchestration.getThreadProjection")
				switch tc.name {
				case "lookup rejected":
					reject("OrchestrationV2GetThreadProjectionError")
				case "aged out":
					w.success(state(runRecord("other", "running")))
				}
			})
			id, err := f.client.Submit(t.Context(), bridge.Message{ID: "mobile:test", Thread: "thread", Text: "hello", Steer: true})
			if id != "" || !errors.Is(err, tc.cause) || errors.Is(err, bridge.ErrAcceptedWithoutRun) != (tc.marker == bridge.ErrAcceptedWithoutRun) || errors.Is(err, bridge.ErrDispatchRejected) != (tc.marker == bridge.ErrDispatchRejected) {
				t.Fatalf("unexpected result %q %v", id, err)
			}
		})
	}
}

func TestPhotoDispatchProof(t *testing.T) {
	m := bridge.Message{ID: "mobile:photo", Thread: "thread", Text: "photo", Steer: true, Photos: []bridge.Photo{{Name: "photo.jpg", MIME: "image/jpeg", Data: []byte{0, 1, 2}}}}
	f := setup(t, func(w *wire) {
		w.expect("orchestration.getThreadProjection")
		p := state(runRecord("active", "running"))
		if w.uploads.Load() > 0 {
			p["turnItems"] = []object{{"type": "user_message", "threadId": "thread", "messageId": bridge.CommandKey(m.ID), "runId": "active"}}
			w.success(p)
			return
		}
		w.success(p)
		w.expect("attachments.createUploadUrl")
		w.success(object{"attachmentId": "pending-00000000-0000-4000-a000-000000000000", "relativeUrl": "/api/attachments/upload/slot.signature"})
		cmd := w.expect("orchestration.dispatchCommand")
		if cmd["messageId"] != bridge.CommandKey(m.ID) {
			t.Error("unstable message ID")
		}
		w.success(object{"sequence": 5})
		w.expect("orchestration.getThreadProjection")
		w.success(p)
	})
	if id, err := f.client.Submit(t.Context(), m); id != "" || !errors.Is(err, bridge.ErrAcceptedWithoutRun) {
		t.Fatal(id, err)
	}
	if id, err := f.client.Submit(t.Context(), m); id != "active" || err != nil || f.uploads.Load() != 1 {
		t.Fatal(id, err, f.uploads.Load())
	}
}
