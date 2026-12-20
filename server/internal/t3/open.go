package t3

import (
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
)

// A plain assistant link, a nested agent call, or another run's tool call
// must never cause navigation. Reject ambiguous multiple destinations.
func (p projection) actions(thread, id string) (string, *bridge.Navigation) {
	var nav *bridge.Navigation
	var found string
	for _, i := range p.TurnItems {
		if i.ThreadID != thread || i.RunID != id || i.ParentItemID != "" || i.Type != "dynamic_tool" || i.Streaming || i.Delivery == "async" || i.Status != "completed" {
			continue
		}
		switch i.ToolName {
		case "mobile_links.mobile_navigate", "mcp__mobile_links__mobile_navigate", "mcp__mobile_links.mobile_navigate":
			var coords struct{ Latitude, Longitude *float64 }
			if json.Unmarshal(i.Input, &coords) != nil || coords.Latitude == nil || coords.Longitude == nil {
				return "", nil
			}
			n := bridge.Navigation{Latitude: *coords.Latitude, Longitude: *coords.Longitude}
			if !n.Valid() || nav != nil && *nav != n {
				return "", nil
			}
			nav = &n
			continue
		case "mobile_links.mobile_open_url", "mcp__mobile_links__mobile_open_url", "mcp__mobile_links.mobile_open_url":
		default:
			continue
		}
		var arg struct {
			URL string `json:"url"`
		}
		if json.Unmarshal(i.Input, &arg) != nil || !bridge.SafeLink(arg.URL) || found != "" && found != arg.URL {
			return "", nil
		}
		found = arg.URL
	}
	return found, nav
}
