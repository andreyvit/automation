package t3

import (
	"context"
	"encoding/json"
	"github.com/andreyvit/automation/server/internal/bridge"
)

func (c *Client) PhotoActive(ctx context.Context, thread, id string, call bridge.PhotoCall) bool {
	ws, err := c.connect(ctx)
	if err != nil {
		return false
	}
	defer ws.CloseNow()
	p, err := ws.projection(ctx, thread, "runs", "turnItems")
	return err == nil && p.photoActive(thread, id, call)
}
func (p projection) photoActive(thread, id string, call bridge.PhotoCall) bool {
	active := false
	for _, r := range p.Runs {
		if r.ThreadID == thread && r.ID == id && r.Status == "running" {
			active = true
		}
	}
	if !active {
		return false
	}
	server, name := "mobile_photos", "mobile_recent_photos"
	if call.URL != "" {
		server, name = "mobile_links", "mobile_can_open_url"
	}
	if call.AssetID != "" {
		name = "mobile_get_photo"
	}
	for _, i := range p.TurnItems {
		if i.RunID != id || i.ThreadID != thread || i.ParentItemID != "" || i.Delivery == "async" || i.Type != "dynamic_tool" || i.Status != "running" {
			continue
		}
		if i.ToolName != server+"."+name && i.ToolName != "mcp__"+server+"__"+name && i.ToolName != "mcp__"+server+"."+name {
			continue
		}
		var got bridge.PhotoCall
		if json.Unmarshal(i.Input, &got) == nil && got == call {
			return true
		}
	}
	return false
}
