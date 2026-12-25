package mobile

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

type healthDay struct {
	SchemaVersion  int                  `json:"schemaVersion"`
	Day            string               `json:"day"`
	TimeZone       string               `json:"timeZone"`
	ExportedAt     time.Time            `json:"exportedAt"`
	QueriedThrough time.Time            `json:"queriedThrough"`
	Complete       *bool                `json:"dayComplete"`
	Last           map[string]time.Time `json:"metricLastSampleAt"`
	Data           struct {
		Metrics []json.RawMessage `json:"metrics"`
	} `json:"data"`
	names []string
}

const maxHealthDayBytes = 16 << 20

var healthUnits = map[string]string{
	"active_energy":                     "kcal",
	"apple_exercise_time":               "min",
	"apple_sleeping_wrist_temperature":  "degF",
	"apple_stand_hour":                  "count",
	"apple_stand_time":                  "min",
	"blood_oxygen_saturation":           "%",
	"blood_pressure":                    "mmHg",
	"breathing_disturbances":            "count",
	"cardio_recovery":                   "count/min",
	"flights_climbed":                   "count",
	"heart_rate":                        "count/min",
	"heart_rate_variability":            "ms",
	"mindful_minutes":                   "min",
	"resting_heart_rate":                "count/min",
	"running_cadence":                   "count/min",
	"running_ground_contact_time":       "ms",
	"running_power":                     "W",
	"running_speed":                     "mi/hr",
	"running_stride_length":             "m",
	"running_vertical_oscillation":      "cm",
	"sleep_analysis":                    "hr",
	"step_count":                        "count",
	"time_in_daylight":                  "min",
	"vo2_max":                           "ml/(kg·min)",
	"walking_asymmetry_percentage":      "%",
	"walking_double_support_percentage": "%",
	"walking_heart_rate_average":        "count/min",
	"walking_running_distance":          "mi",
	"walking_speed":                     "mi/hr",
	"walking_step_length":               "in",
	"weight_body_mass":                  "lb",
}

func (d *healthDay) valid(day string) bool {
	date, err := time.Parse(time.DateOnly, day)
	if err != nil || d.Day != day || d.SchemaVersion != 1 || d.Complete == nil || d.Data.Metrics == nil || d.Last == nil ||
		d.ExportedAt.IsZero() || d.QueriedThrough.IsZero() || d.QueriedThrough.After(d.ExportedAt) || d.TimeZone == "" || d.TimeZone == "Local" {
		return false
	}
	loc, err := time.LoadLocation(d.TimeZone)
	if err != nil {
		return false
	}
	midnight := time.Date(date.Year(), date.Month(), date.Day()+1, 0, 0, 0, 0, loc)
	if *d.Complete && d.QueriedThrough.Before(midnight) {
		return false
	}
	seen := map[string]bool{}
	for _, raw := range d.Data.Metrics {
		var m struct {
			Name, Units string
			Data        []struct {
				Date, Source                   string
				Qty, Min, Avg, Max, TotalSleep *float64
				Systolic, Diastolic            *float64
				SleepStart, SleepEnd           string
			}
		}
		if json.Unmarshal(raw, &m) != nil || m.Units == "" || healthUnits[m.Name] != m.Units || seen[m.Name] || len(m.Data) == 0 || d.Last[m.Name].IsZero() {
			return false
		}
		for _, row := range m.Data {
			if _, err := time.Parse("2006-01-02 15:04:05 -0700", row.Date); err != nil {
				return false
			}
			switch m.Name {
			case "blood_pressure":
				if row.Systolic == nil || row.Diastolic == nil || row.Qty != nil {
					return false
				}
			case "heart_rate":
				if row.Min == nil || row.Avg == nil || row.Max == nil {
					return false
				}
			case "sleep_analysis":
				if row.TotalSleep == nil || row.SleepStart == "" || row.SleepEnd == "" {
					return false
				}
			default:
				if row.Qty == nil {
					return false
				}
			}
		}
		seen[m.Name] = true
		d.names = append(d.names, m.Name)
	}
	return len(d.Last) == len(seen)
}

func (d *healthDay) merge(old healthDay) string {
	switch {
	case !d.ExportedAt.After(old.ExportedAt):
		return "stale_snapshot"
	case *old.Complete && !*d.Complete:
		return "day_complete_downgrade"
	case len(old.names) > 0 && len(d.names) == 0:
		return "empty_overwrite_rejected"
	}
	// HealthKit returns no samples when permission disappears.
	for i, name := range old.names {
		if _, ok := d.Last[name]; !ok {
			d.Data.Metrics = append(d.Data.Metrics, old.Data.Metrics[i])
			d.Last[name] = old.Last[name]
		}
	}
	return ""
}

func (a *API) putHealthDay(w http.ResponseWriter, r *http.Request) {
	id := a.authenticate(w, r)
	if id == "" {
		return
	}
	receipt, ok := parseHealthReceipt(r.Header, a.now())
	if ok {
		defer func() { a.healthReceipts.record(id, receipt) }()
	}
	receipt.Outcome = "storage_error"
	day := r.PathValue("day")
	var d healthDay
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxHealthDayBytes))
	if err != nil || json.Unmarshal(raw, &d) != nil || !d.valid(day) {
		receipt.Outcome = "invalid_health_day"
		fail(w, 422, "invalid_health_day")
		return
	}
	dir := filepath.Join(filepath.Dir(a.db.Path()), "health", id)
	path := filepath.Join(dir, "HealthAutoExport-"+day+".json")
	// The service holds the exclusive state.db lock for its lifetime.
	a.healthMu.Lock()
	defer a.healthMu.Unlock()
	if !a.stillEnrolled(r, id) {
		receipt.Outcome = "revoked"
		fail(w, 401, "invalid_token")
		return
	}
	previous, err := os.ReadFile(path)
	if err == nil {
		var old healthDay
		if json.Unmarshal(previous, &old) != nil || !old.valid(day) {
			fail(w, 500, "storage_error")
			return
		}
		if code := d.merge(old); code != "" {
			receipt.Outcome = code
			reply(w, 409, map[string]any{"error": map[string]any{"code": code, "message": "Snapshot conflicts with stored day.", "currentExportedAt": old.ExportedAt, "currentDayComplete": *old.Complete}})
			return
		}
		if len(d.Data.Metrics) > len(d.names) {
			// Preserve additive top-level metadata and the original sample rows.
			var fields map[string]any
			decoder := json.NewDecoder(bytes.NewReader(raw))
			decoder.UseNumber()
			if err = decoder.Decode(&fields); err == nil {
				fields["data"] = d.Data
				fields["metricLastSampleAt"] = d.Last
				raw, err = json.Marshal(fields)
			}
		}
	} else if os.IsNotExist(err) {
		err = nil
	}
	// An older client can omit metrics that we reattach during the merge.
	// The resulting file must still fit the Mac reader's limit.
	if len(raw) > maxHealthDayBytes {
		receipt.Outcome = "invalid_health_day"
		fail(w, 422, "invalid_health_day")
		return
	}
	if err != nil || writeHealthDay(dir, path, raw) != nil {
		fail(w, 500, "storage_error")
		return
	}
	receipt.Outcome = "stored"
	reply(w, 200, map[string]any{"day": day, "exportedAt": d.ExportedAt, "dayComplete": *d.Complete, "metricsCount": len(d.Data.Metrics), "stored": true})
}

func writeHealthDay(dir, path string, raw []byte) error {
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".upload-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(raw); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return err
	}
	folder, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer folder.Close()
	return folder.Sync()
}
