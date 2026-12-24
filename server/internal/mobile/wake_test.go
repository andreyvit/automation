package mobile

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestWake(t *testing.T) {
	a := setup(t)
	const id = "00000000-0000-0000-0000-000000000001"
	a.Mint()
	phone, _, _, _ := a.redeem(a.code, id)
	sender := strings.Repeat("b", 64)
	a.push.token = sender
	reg := strings.ReplaceAll(fixture(t, "device-registration"), "com.andreyvit.AutomationMobile", "com.tarantsov.automation.mobile")
	if request(a, "PUT", "/v1/mobile/devices/"+id, reg, phone).Code != 200 {
		t.Fatal("registration")
	}
	now := time.Now().UTC()
	a.now = func() time.Time { return now }
	var wakeID string
	calls := 0
	a.push.send = func(_ context.Context, _ registration, v Alert, p []byte) Result {
		calls++
		data := decode(t, string(p))
		aps := data["aps"].(map[string]any)
		if aps["sound"] != "Wake.wav" || aps["category"] != "WAKE_UP" || aps["content-available"] != float64(1) || v.TTL > 40 {
			t.Fatal("invalid wake")
		}
		if wakeID != "" && wakeID != v.AlertID {
			t.Fatal("unstable id")
		}
		wakeID = data["wakeId"].(string)
		return Result{Status: "accepted_by_apns"}
	}
	v := Alert{"incident", "planner", "env", "thread", "Wake", "Check", 120, "time-sensitive"}
	post := func(token string, status int) WakeStatus {
		raw, _ := json.Marshal(v)
		r := request(a, "POST", "/v1/mobile/wake", string(raw), token)
		if r.Code != status {
			t.Fatalf("status %d: %s", r.Code, r.Body.String())
		}
		var s WakeStatus
		json.Unmarshal(r.Body.Bytes(), &s)
		return s
	}
	step := func(want int) {
		t.Helper()
		if _, e := a.wakeStep(context.Background()); e != nil || calls != want {
			t.Fatalf("calls=%d err=%v", calls, e)
		}
	}
	post(phone, 403)
	v.TTL = 901
	post(sender, 422)
	v.TTL = 120
	post(sender, 202)
	step(1)
	post(sender, 202)
	step(1)
	v.AlertID = "second"
	post(sender, 409)
	v.AlertID = "incident"
	now = now.Add(45 * time.Second)
	step(2)
	ack := func(token, key string, want int) {
		if request(a, "POST", "/v1/mobile/wake/ack", `{"wakeId":"`+key+`"}`, token).Code != want {
			t.Fatal("ack")
		}
	}
	ack("", wakeID, 401)
	ack(phone, strings.Repeat("x", 32), 204)
	if s := post(sender, 202); s.State != "scheduled" || s.Accepted != 2 {
		t.Fatal(s)
	}
	ack(phone, wakeID, 204)
	now = now.Add(time.Minute)
	step(2)
	if post(sender, 202).State != "acknowledged" {
		t.Fatal("lost ack")
	}
	v.AlertID = "second"
	post(sender, 202)
	now = now.Add(121 * time.Second)
	step(2)
	if post(sender, 202).State != "expired" {
		t.Fatal("lost expiry")
	}
}
