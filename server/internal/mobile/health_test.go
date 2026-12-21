package mobile

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

const healthURL = "/v1/health/days/2026-06-15"

func TestHealthDay(t *testing.T) {
	a := setup(t)
	issue := func(id string) string { a.Mint(); token, _, _, _ := a.redeem(a.code, id); return token }
	phone, other := issue("one"), issue("two")
	a.push.token = strings.Repeat("b", 64)
	raw := fixture(t, "health-day-2026-06-15")
	put := func(body, token string, status int) map[string]any {
		t.Helper()
		w := request(a, "PUT", healthURL, body, token)
		if w.Code != status || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("expected %d got %d", status, w.Code)
		}
		return decode(t, w.Body.String())
	}
	put(raw, "", 401)
	put(raw, a.push.token, 403)
	partial := strings.Replace(raw, `"dayComplete":true`, `"dayComplete":false`, 1)
	put(partial, other, 200)
	if ack := put(raw, phone, 200); ack["stored"] != true || ack["dayComplete"] != true || ack["metricsCount"] != float64(21) || ack["day"] != "2026-06-15" || ack["exportedAt"] != "2026-06-16T07:10:04Z" {
		t.Fatal("ack")
	}
	path := filepath.Join(filepath.Dir(a.db.Path()), "health", "one", "HealthAutoExport-2026-06-15.json")
	for p, mode := range map[string]os.FileMode{path: 0600, filepath.Dir(path): 0700} {
		if info, err := os.Stat(p); err != nil || info.Mode().Perm() != mode {
			t.Fatal("private storage", err)
		}
	}
	conflict := func(body, code string) {
		t.Helper()
		e := put(body, phone, 409)["error"].(map[string]any)
		if e["code"] != code || e["currentDayComplete"] != true || e["currentExportedAt"] != "2026-06-16T07:10:04Z" {
			t.Fatal("conflict", e)
		}
	}
	conflict(raw, "stale_snapshot")
	conflict(strings.Replace(raw, "07:10:04", "07:10:03", 1), "stale_snapshot")
	conflict(strings.Replace(partial, "07:10:04", "07:10:05", 1), "day_complete_downgrade")
	doc := decode(t, raw)
	doc["exportedAt"] = "2026-06-16T07:10:06Z"
	data := doc["data"].(map[string]any)
	metrics := data["metrics"].([]any)
	last := doc["metricLastSampleAt"].(map[string]any)
	data["metrics"] = []any{}
	doc["metricLastSampleAt"] = map[string]any{}
	encode := func() string {
		b, err := json.Marshal(doc)
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	conflict(encode(), "empty_overwrite_rejected")
	if b, err := os.ReadFile(path); err != nil || string(b) != raw {
		t.Fatal("conflict changed snapshot")
	}
	data["metrics"] = metrics[:1]
	doc["metricLastSampleAt"] = map[string]any{"active_energy": last["active_energy"]}
	doc["extra"] = "retained"
	if put(encode(), phone, 200)["metricsCount"] != float64(21) {
		t.Fatal("partial merge")
	}
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	stored := decode(t, string(b))
	if stored["extra"] != "retained" || stored["metricLastSampleAt"].(map[string]any)["step_count"] != last["step_count"] || len(stored["data"].(map[string]any)["metrics"].([]any)) != 21 {
		t.Fatal("lost metadata or metrics")
	}
	if b, err := os.ReadFile(filepath.Join(filepath.Dir(filepath.Dir(path)), "two", filepath.Base(path))); err != nil || string(b) != partial {
		t.Fatal("cross-device write")
	}
}

func TestHealthValidation(t *testing.T) {
	a := setup(t)
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	raw := fixture(t, "health-day-2026-06-15")
	for from, to := range map[string]string{"07:10:00": "06:59:59", "07:10:04": "07:09:59", "America/Los_Angeles": "Invalid/Place", `"schemaVersion":1`: `"schemaVersion":2`, `"dayComplete":true`: `"dayComplete":null`, "2026-06-15": "2026-06-14", "kcal": "kg", `"metrics":[`: `"metrics":null,"ignored":[`, "07:10:04Z": "invalid"} {
		if w := request(a, "PUT", healthURL, strings.ReplaceAll(raw, from, to), token); w.Code != 422 {
			t.Errorf("%s got %d", from, w.Code)
		}
	}
	if w := request(a, "PUT", "/v1/health/days/2026-06-31", strings.ReplaceAll(raw, "2026-06-15", "2026-06-31"), token); w.Code != 422 {
		t.Fatal(w.Code)
	}
	if w := request(a, "PUT", healthURL, strings.Replace(raw, "07:10:00", "07:00:00", 1), token); w.Code != 200 {
		t.Fatal(w.Code)
	}
}

func TestConcurrentHealthRetry(t *testing.T) {
	a := setup(t)
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	raw := fixture(t, "health-day-2026-06-15")
	var wg sync.WaitGroup
	results := make(chan int, 5)
	for range cap(results) {
		wg.Go(func() { results <- request(a, "PUT", healthURL, raw, token).Code })
	}
	wg.Wait()
	close(results)
	counts := map[int]int{}
	for status := range results {
		counts[status]++
	}
	if counts[200] != 1 || counts[409] != 4 {
		t.Fatal(counts)
	}
}
