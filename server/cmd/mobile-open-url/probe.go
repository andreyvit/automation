package main

import (
	"context"
	"encoding/json"
	"net"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type probeInput struct {
	URL    string `json:"url"`
	RunKey string `json:"runKey"`
}
type availability struct {
	Status string `json:"status"`
}

func probe(ctx context.Context, _ *mcp.CallToolRequest, in probeInput) (*mcp.CallToolResult, availability, error) {
	unknown := availability{"unknown"}
	if len(in.RunKey) != 64 || !bridge.SafeLink(in.URL) {
		return nil, unknown, nil
	}
	conn, err := net.DialTimeout("unix", "/srv/automation-server/data/photos.sock", time.Second)
	if err != nil {
		return nil, unknown, nil
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	conn.SetDeadline(time.Now().Add(15 * time.Second))
	var response availability
	if json.NewEncoder(conn).Encode(in) != nil || json.NewDecoder(conn).Decode(&response) != nil || (response.Status != "available" && response.Status != "unavailable") {
		return nil, unknown, nil
	}
	return nil, response, nil
}
