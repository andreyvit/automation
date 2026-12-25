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

func TestRunningHealthRollingUpgrade(t *testing.T) {
	a := setup(t)
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	put := func(body string, want int) map[string]any {
		t.Helper()
		w := request(a, "PUT", healthURL, body, token)
		if w.Code != want {
			t.Fatalf("got %d, want %d", w.Code, want)
		}
		return decode(t, w.Body.String())
	}
	old := fixture(t, "health-day-2026-06-15")
	put(old, 200)
	doc := decode(t, old)
	data := doc["data"].(map[string]any)
	last := doc["metricLastSampleAt"].(map[string]any)
	for name, unit := range map[string]string{
		"running_stride_length": "m", "running_ground_contact_time": "ms",
		"running_vertical_oscillation": "cm", "running_speed": "mi/hr",
		"running_power": "W", "running_cadence": "count/min",
	} {
		date := "2026-06-15 08:15:00 -0700"
		if name == "running_cadence" {
			date = "2026-06-15 08:15:27 -0700"
		}
		row := map[string]any{"date": date, "qty": 1.25, "source": "Synthetic Watch"}
		data["metrics"] = append(data["metrics"].([]any), map[string]any{
			"name": name, "units": unit, "data": []any{row},
		})
		last[name] = "2026-06-15T08:16:00-07:00"
	}
	doc["exportedAt"] = "2026-06-16T07:10:05Z"
	encode := func() string {
		b, err := json.Marshal(doc)
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	full := encode()
	for _, bad := range []string{
		strings.Replace(full, `"running_power","units":"W"`, `"running_power","units":"kW"`, 1),
		strings.Replace(full, `"qty":1.25`, `"qty":null`, 1),
		strings.Replace(full, `"source":"Synthetic Watch"`, `"source":42`, 1),
		strings.Replace(full, "08:15:27 -0700", "invalid", 1),
		strings.Replace(full, `"running_cadence":`, `"unknown":`, 1),
		strings.ReplaceAll(full, "running_stride_length", "unknown"),
	} {
		put(bad, 422)
	}
	if put(full, 200)["metricsCount"] != float64(27) {
		t.Fatal("running metrics missing")
	}
	// A newer legacy upload omits all running metrics. It must preserve all six.
	legacy := strings.Replace(old, "07:10:04Z", "07:10:06Z", 1)
	if put(legacy, 200)["metricsCount"] != float64(27) {
		t.Fatal("legacy client dropped running metrics")
	}
	put(full, 409)
	// A subsequent correction replaces the cadence value and its freshness together.
	corrected := strings.Replace(full, "07:10:05Z", "07:10:07Z", 1)
	corrected = strings.Replace(corrected, `08:15:27 -0700","qty":1.25`, `08:15:27 -0700","qty":172.5`, 1)
	corrected = strings.Replace(corrected, `"running_cadence":"2026-06-15T08:16`, `"running_cadence":"2026-06-15T08:17`, 1)
	put(corrected, 200)
	put(strings.Replace(legacy, "07:10:06Z", "07:10:08Z", 1), 200)
	path := filepath.Join(filepath.Dir(a.db.Path()), "health", "one", "HealthAutoExport-2026-06-15.json")
	stored, err := os.ReadFile(path)
	if err != nil || !strings.Contains(string(stored), `08:15:27 -0700","qty":172.5,"source":"Synthetic Watch"`) ||
		!strings.Contains(string(stored), `"running_cadence":"2026-06-15T08:17:00-07:00"`) {
		t.Fatal("lost corrected segment or last sample timestamp", err)
	}
}

func TestHealthDaySizeLimit(t *testing.T) {
	a := setup(t)
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	raw := fixture(t, "health-day-2026-06-15")
	atLimit := raw + strings.Repeat(" ", (16<<20)-len(raw))
	if w := request(a, "PUT", healthURL, atLimit, token); w.Code != 200 {
		t.Fatal(w.Code)
	}
	// A small newer request can grow beyond the limit when re-encoded with
	// omitted metrics. JSON encoding escapes each '<' as six bytes.
	partial := strings.Replace(raw, "07:10:04Z", "07:10:05Z", 1)
	doc := decode(t, partial)
	data := doc["data"].(map[string]any)
	data["metrics"] = data["metrics"].([]any)[:1]
	doc["metricLastSampleAt"] = map[string]any{"active_energy": "2026-06-15T08:15:00-07:00"}
	b, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	oversizeMerge := `{"extra":"` + strings.Repeat("<", 3<<20) + `",` + string(b[1:])
	for _, body := range []string{atLimit + " ", oversizeMerge} {
		if w := request(a, "PUT", healthURL, body, token); w.Code != 422 {
			t.Fatal(w.Code)
		}
	}
	path := filepath.Join(filepath.Dir(a.db.Path()), "health", "one", "HealthAutoExport-2026-06-15.json")
	if b, err := os.ReadFile(path); err != nil || string(b) != atLimit {
		t.Fatal("rejected upload changed stored day", err)
	}
}

func TestHealthArchiveMetrics(t *testing.T) {
	a := setup(t)
	a.Mint()
	token, _, _, _ := a.redeem(a.code, "one")
	put := func(body string, want int) {
		t.Helper()
		if w := request(a, "PUT", healthURL, body, token); w.Code != want {
			t.Fatalf("got %d, want %d", w.Code, want)
		}
	}
	legacy := fixture(t, "health-day-2026-06-15")
	put(legacy, 200)
	const snapshot = `{
		"schemaVersion":1,"day":"2026-06-15","timeZone":"America/Los_Angeles",
		"exportedAt":"2026-06-16T07:10:05Z","queriedThrough":"2026-06-16T07:10:00Z","dayComplete":true,
		"metricLastSampleAt":{
			"vo2_max":"2026-06-15T15:00:00Z","mindful_minutes":"2026-06-15T15:00:00Z",
			"cardio_recovery":"2026-06-15T15:00:00Z","blood_pressure":"2026-06-15T15:01:00Z"
		},
		"data":{"metrics":[
			{"name":"vo2_max","units":"ml/(kg·min)","data":[{"date":"2026-06-15 08:00:00 -0700","qty":45.5,"source":"Test"}]},
			{"name":"mindful_minutes","units":"min","data":[{"date":"2026-06-15 08:00:00 -0700","qty":2.5,"source":"Test"}]},
			{"name":"cardio_recovery","units":"count/min","data":[{"date":"2026-06-15 08:00:00 -0700","qty":22,"source":"Test"}]},
			{"name":"blood_pressure","units":"mmHg","data":[
				{"date":"2026-06-15 08:01:00 -0700","systolic":120,"diastolic":80,"source":"Test"}
			]}
		]}}`
	put(snapshot, 200)
	correction := strings.NewReplacer("07:10:05Z", "07:10:06Z", "15:01:00Z", "15:02:00Z", "08:01:00", "08:02:00",
		`"systolic":120,"diastolic":80`, `"systolic":117.5,"diastolic":77.5`).Replace(snapshot)
	for from, to := range map[string]string{
		"ml/(kg·min)": "ml/kg/min", "mmHg": "min", `"qty":22`: `"qty":null`,
		`"blood_pressure":`: `"other":`, `"systolic":117.5,`: "", `"diastolic":77.5`: `"diastolic":null`,
		`"systolic":117.5`: `"systolic":"117.5"`, `"diastolic":77.5,`: `"qty":1,"diastolic":77.5,`,
		`,"diastolic":77.5`: `},{"date":"2026-06-15 08:02:00 -0700","diastolic":77.5`,
	} {
		t.Run(from, func(t *testing.T) {
			w := request(a, "PUT", healthURL, strings.Replace(correction, from, to, 1), token)
			if w.Code != 422 {
				t.Fatal(w.Code)
			}
		})
	}
	path := filepath.Join(filepath.Dir(a.db.Path()), "health", "one", "HealthAutoExport-2026-06-15.json")
	check := func(pair, timestamp string) {
		t.Helper()
		b, err := os.ReadFile(path)
		if err != nil || !strings.Contains(string(b), pair) || !strings.Contains(string(b), timestamp) || strings.Count(string(b), `"systolic"`) != 1 {
			t.Fatal("incorrect stored pair or timestamp", err)
		}
	}
	check(`"systolic":120,"diastolic":80,"source":"Test"`, `"blood_pressure":"2026-06-15T15:01:00Z"`)
	put(correction, 200)
	put(snapshot, 409)
	put(strings.Replace(legacy, "07:10:04Z", "07:10:07Z", 1), 200)
	check(`"systolic":117.5,"diastolic":77.5,"source":"Test"`, `"blood_pressure":"2026-06-15T15:02:00Z"`)
}
