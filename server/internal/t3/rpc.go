package t3

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
)

type object = map[string]any

// One socket per operation. Unary requests are sequential. Wait owns its
// subscription and can issue a read on the same socket at a state transition.
type socket struct {
	*websocket.Conn
	environment  string
	next         int
	subscription string
	pending      []frame
}

// Check verifies the pinned host, ticket exchange, upgrade and Effect RPC.
func (c *Client) Check(ctx context.Context) error {
	ws, err := c.connect(ctx)
	if err != nil {
		return err
	}
	defer ws.CloseNow()
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if err = ws.write(ctx, object{"_tag": "Ping"}); err != nil {
		return err
	}
	f, err := ws.read(ctx)
	if err != nil {
		return err
	}
	if f.Tag != "Pong" {
		return ErrProtocol
	}
	return nil
}

func (c *Client) connect(ctx context.Context) (*socket, error) {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	env, err := c.environment(ctx)
	if err != nil {
		return nil, err
	}
	var rejected string
	for {
		s, err := c.credentials(ctx, env, rejected)
		if err != nil {
			return nil, err
		}
		proof, err := s.proof("POST", ticketPath, s.Token)
		if err != nil {
			return nil, err
		}
		var res struct{ Ticket string }
		err = c.request(ctx, "POST", ticketPath, nil, "", proof, s.Token, &res)
		if errors.Is(err, ErrAuth) && rejected == "" {
			// The server clock may put this credential past expiry.
			rejected = s.Token
			continue
		}
		if err != nil {
			return nil, err
		}
		if res.Ticket == "" {
			return nil, ErrProtocol
		}
		proof, err = s.proof("GET", "/ws", res.Ticket)
		if err != nil {
			return nil, err
		}
		query := url.Values{"wsTicket": {res.Ticket}, "dpop": {proof}, "orchestrationProtocol": {"2"}}
		endpoint := "ws" + strings.TrimPrefix(c.base, "http") + "/ws?" + query.Encode()
		conn, resp, err := websocket.Dial(ctx, endpoint, &websocket.DialOptions{HTTPClient: c.http})
		if err != nil {
			if resp != nil {
				return nil, httpError(resp.StatusCode)
			}
			return nil, connectionError(ctx)
		}
		conn.SetReadLimit(64 << 20)
		return &socket{Conn: conn, environment: env}, nil
	}
}

type frame struct {
	Tag       string `json:"_tag"`
	RequestID string
	Values    []json.RawMessage
	Exit      struct {
		Tag   string `json:"_tag"`
		Value json.RawMessage
		Cause []struct {
			Error struct {
				Tag string `json:"_tag"`
			}
		}
	}
}

func (ws *socket) write(ctx context.Context, v object) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	data, err := json.Marshal(v)
	if err != nil {
		return ErrProtocol
	}
	if ws.Write(ctx, websocket.MessageText, data) != nil {
		return connectionError(ctx)
	}
	return nil
}

func (ws *socket) read(ctx context.Context) (frame, error) {
	// The host sends an unsolicited Pong every 20 seconds while idle.
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	var f frame
	_, data, err := ws.Read(ctx)
	if err != nil {
		return f, connectionError(ctx)
	}
	if json.Unmarshal(data, &f) != nil {
		return f, ErrProtocol
	}
	return f, nil
}

func (ws *socket) request(ctx context.Context, method string, payload object) (string, error) {
	ws.next++
	id := strconv.Itoa(ws.next)
	return id, ws.write(ctx, object{"_tag": "Request", "id": id, "tag": method, "payload": payload, "headers": []string{}})
}

func (ws *socket) receive(ctx context.Context, id string) (frame, error) {
	for {
		f, err := ws.read(ctx)
		if err != nil {
			return f, err
		}
		if f.Tag == "Pong" {
			continue
		}
		if f.Tag == "Exit" && f.Exit.Tag == "Failure" {
			for _, cause := range f.Exit.Cause {
				switch cause.Error.Tag {
				case "EnvironmentAuthorizationError":
					return f, ErrAuth
				case "OrchestrationV2DispatchCommandError", "OrchestrationV2GetThreadProjectionError":
					return f, ErrRejected
				}
			}
			return f, ErrProtocol
		}
		if f.RequestID == id {
			return f, nil
		}
		if ws.subscription != "" && f.RequestID == ws.subscription && f.Tag == "Chunk" {
			// T3 allows eight in-flight chunks before it needs our Ack.
			if len(ws.pending) >= 8 {
				return f, ErrProtocol
			}
			ws.pending = append(ws.pending, f)
			continue
		}
		return f, ErrProtocol
	}
}

func (ws *socket) call(ctx context.Context, method string, payload object, out any) error {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	id, err := ws.request(ctx, method, payload)
	if err != nil {
		return err
	}
	f, err := ws.receive(ctx, id)
	if err != nil {
		return fmt.Errorf("%s: %w", method, err)
	}
	if f.Tag != "Exit" || f.Exit.Tag != "Success" || json.Unmarshal(f.Exit.Value, out) != nil {
		return ErrProtocol
	}
	return nil
}

// CheckThread confirms read access without starting a turn or logging content.
func (c *Client) CheckThread(ctx context.Context, thread string) error {
	ws, err := c.connect(ctx)
	if err != nil {
		return err
	}
	defer ws.CloseNow()
	_, err = ws.projection(ctx, thread, "runs")
	return err
}
