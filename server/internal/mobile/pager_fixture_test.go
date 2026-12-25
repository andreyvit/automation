package mobile

import (
	"encoding/json"
	"os"
	"reflect"
	"testing"
	"time"
)

func TestPagerFixtures(t *testing.T) {
	now := time.Unix(1798179910, 0)
	e1 := pageJob{
		PageStatus: PageStatus{ID: "fixture-e1", PageID: "abcdef0123456789abcdef0123456789", Level: "E1", Until: now.Add(time.Hour)},
		BotID:      "chief", Title: "E1: Fixture", Body: "Review the test.",
	}
	w := pageJob{
		PageStatus: PageStatus{ID: "fixture-w", PageID: "0123456789abcdef0123456789abcdef", Level: "W", Until: now.Add(time.Hour)},
		BotID:      "chief", Title: "W: Fixture", Body: "By 10:00, review the test.",
	}
	for name, payload := range map[string][]byte{
		"gentle": e1.payload(now, false, ""),
		"loud":   e1.payload(now, true, ""),
		"cancel": e1.payload(now, false, "Alex took over."),
		"w":      w.payload(now, false, ""),
	} {
		t.Run(name, func(t *testing.T) {
			fixture, err := os.ReadFile("../../testdata/pager/" + name + ".json")
			if err != nil {
				t.Fatal(err)
			}
			var got, want map[string]any
			if err := json.Unmarshal(fixture, &want); err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(payload, &got); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(got, want) {
				t.Errorf("generated %s\nfixture %s", payload, fixture)
			}
		})
	}
}
