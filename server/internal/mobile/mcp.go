package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// ServeControl accepts only local connections in the service's owner-only
// data directory. The MCP process can read/change state, never fetch config.
func (a *API) ServeControl(l net.Listener) error {
	for {
		c, err := l.Accept()
		if err != nil {
			return err
		}
		a.control(c)
	}
}
func (a *API) control(c net.Conn) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(3 * time.Second))
	var p Change
	d := json.NewDecoder(io.LimitReader(c, 1024))
	d.DisallowUnknownFields()
	if d.Decode(&p) != nil {
		return
	}
	state, _, err := a.update(p)
	if errors.Is(err, invalidChange) {
		_ = json.NewEncoder(c).Encode(map[string]string{"error": "invalid bot or speed"})
		return
	}
	if err == nil {
		_ = json.NewEncoder(c).Encode(state)
	}
}

type voiceInput struct {
	Speed *float64 `json:"speed,omitempty" jsonschema:"Playback speed from 0.5 to 2.0 in steps of 0.1. Omit to read."`
}
type switchInput struct {
	Bot string `json:"botId" jsonschema:"Configured Mobile bot ID, for example chief or therapy."`
}
type settings struct {
	Speed    float64 `json:"speed"`
	Bot      string  `json:"botId"`
	Revision int64   `json:"switchRevision"`
}

func controlCall(ctx context.Context, path string, p Change) (settings, error) {
	var out settings
	c, err := (&net.Dialer{Timeout: 3 * time.Second}).DialContext(ctx, "unix", path)
	if err != nil {
		return out, errors.New("mobile controls unavailable")
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(4 * time.Second))
	if err = json.NewEncoder(c).Encode(p); err != nil {
		return out, errors.New("mobile control write failed")
	}
	var response struct {
		State
		Error string `json:"error"`
	}
	if json.NewDecoder(c).Decode(&response) != nil {
		return out, errors.New("mobile control response unavailable")
	}
	if response.Error != "" {
		return out, invalidChange
	}
	return settings{float64(response.Speed) / 10, response.Bot, response.Revision}, nil
}
func controlServer(path string) *mcp.Server {
	s := mcp.NewServer(&mcp.Implementation{Name: "automation-mobile", Version: "1.0.0"}, nil)
	mcp.AddTool(s, &mcp.Tool{Name: "mobile_voice_settings", Description: "Read Mobile speech settings, or set playback speed when requested."}, func(ctx context.Context, _ *mcp.CallToolRequest, in voiceInput) (*mcp.CallToolResult, settings, error) {
		var p Change
		if in.Speed != nil {
			v := *in.Speed * 10
			if v < 5 || v > 20 || math.Round(v) != v {
				return nil, settings{}, errors.New("speed must be 0.5 to 2.0 in steps of 0.1")
			}
			n := int(v)
			p.Speed = &n
		}
		out, err := controlCall(ctx, path, p)
		return nil, out, err
	})
	mcp.AddTool(s, &mcp.Tool{Name: "mobile_switch_thread", Description: "Switch the active Mobile conversation to a configured bot on user request. Does not send a message."}, func(ctx context.Context, _ *mcp.CallToolRequest, in switchInput) (*mcp.CallToolResult, settings, error) {
		out, err := controlCall(ctx, path, Change{Bot: &in.Bot})
		return nil, out, err
	})
	return s
}
func RunMCP(ctx context.Context, path string) error {
	return controlServer(path).Run(ctx, &mcp.StdioTransport{})
}
