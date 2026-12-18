// Package hooks authenticates private automation events for local T3 tasks.
package hooks

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"fmt"
	"io"
	"maps"
	"mime"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"go.etcd.io/bbolt"
)

type Route struct {
	Secret string            `json:"secret"`
	TaskID string            `json:"taskId"`
	Token  string            `json:"token"`
	Fields map[string]string `json:"fields"`
}

const maxBody = 64 << 10
const skew = 5 * time.Minute

var segment = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,128}$`)
var taskID = regexp.MustCompile(`^[a-zA-Z0-9_:-]{1,256}$`)
var fieldName = regexp.MustCompile(`^[a-zA-Z][a-zA-Z0-9_]{0,63}$`)

type handler struct {
	routes map[string]Route
	base   string
	db     *bbolt.DB
	client http.Client
}

// New returns a handler mounted at /hooks/ without stripping the prefix.
func New(baseURL string, routes map[string]Route, db *bbolt.DB) (http.Handler, error) {
	u, err := url.Parse(baseURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || !net.ParseIP(u.Hostname()).IsLoopback() || u.User != nil || (baseURL != u.Scheme+"://"+u.Host && baseURL != u.Scheme+"://"+u.Host+"/") {
		return nil, errors.New("hooks require a loopback T3 HTTP origin")
	}
	if db == nil {
		return nil, errors.New("hooks require a replay database")
	}
	h := &handler{base: strings.TrimSuffix(baseURL, "/"), routes: maps.Clone(routes), db: db, client: http.Client{
		Timeout:       10 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
	for name, r := range routes {
		if !segment.MatchString(name) || !taskID.MatchString(r.TaskID) || !segment.MatchString(r.Token) || len(r.Secret) < 32 || r.Fields == nil {
			return nil, errors.New("invalid hook name, credentials or schema")
		}
		for k, t := range r.Fields {
			if !fieldName.MatchString(k) || (t != "string" && t != "boolean" && t != "integer") {
				return nil, fmt.Errorf("invalid field schema for hook %s", name)
			}
		}
		r.Fields = maps.Clone(r.Fields)
		h.routes[name] = r
	}
	return h, nil
}

func (h *handler) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	name, ok := strings.CutPrefix(req.URL.RequestURI(), "/hooks/")
	route, found := h.routes[name]
	if !ok || !found {
		w.WriteHeader(404)
		return
	}
	if req.Method != "POST" {
		w.Header().Set("Allow", "POST")
		w.WriteHeader(405)
		return
	}
	media, _, err := mime.ParseMediaType(req.Header.Get("Content-Type"))
	if err != nil || media != "application/json" || req.Header.Get("Content-Encoding") != "" {
		w.WriteHeader(415)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, req.Body, maxBody))
	if err != nil {
		var limit *http.MaxBytesError
		if errors.As(err, &limit) {
			w.WriteHeader(413)
		} else {
			w.WriteHeader(400)
		}
		return
	}
	id, signedAt, valid := authenticate(req, body, route.Secret)
	if !valid {
		w.WriteHeader(401)
		return
	}
	if !validFields(body, route.Fields) {
		w.WriteHeader(400)
		return
	}
	if err := h.reserve(name, id, signedAt); err != nil {
		if errors.Is(err, errExpired) {
			w.WriteHeader(401)
		} else if errors.Is(err, errReplay) {
			w.WriteHeader(409)
		} else {
			w.WriteHeader(503)
		}
		return
	}
	dst := h.base + "/api/hooks/" + url.QueryEscape(route.TaskID) + "/" + route.Token
	out, err := http.NewRequestWithContext(req.Context(), "POST", dst, bytes.NewReader(body))
	if err != nil {
		w.WriteHeader(502)
		return
	}
	out.Header.Set("Content-Type", "application/json")
	res, err := h.client.Do(out)
	if err != nil {
		w.WriteHeader(502)
		return
	}
	defer res.Body.Close()
	var ack struct {
		DeliveryID string `json:"deliveryId"`
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, 4097))
	if res.StatusCode != 202 || err != nil || len(data) > 4096 || json.Unmarshal(data, &ack) != nil || ack.DeliveryID == "" {
		w.WriteHeader(502)
		return
	}
	w.WriteHeader(202)
}

func authenticate(req *http.Request, body []byte, secret string) (string, int64, bool) {
	for _, k := range []string{"X-Hook-Timestamp", "X-Hook-ID", "X-Hook-Signature"} {
		if len(req.Header.Values(k)) != 1 {
			return "", 0, false
		}
	}
	ts := req.Header.Get("X-Hook-Timestamp")
	id := req.Header.Get("X-Hook-ID")
	seconds, err := strconv.ParseInt(ts, 10, 64)
	now := time.Now()
	if err != nil || seconds < now.Add(-skew).Unix() || seconds > now.Add(skew).Unix() || !segment.MatchString(id) {
		return "", 0, false
	}
	sig, err := hex.DecodeString(req.Header.Get("X-Hook-Signature"))
	if err != nil {
		return "", 0, false
	}
	mac := hmac.New(sha256.New, []byte(secret))
	fmt.Fprintf(mac, "POST\n%s\n%s\n%s\n", req.URL.Path, ts, id)
	mac.Write(body)
	return id, seconds, hmac.Equal(mac.Sum(nil), sig)
}

func validFields(body []byte, fields map[string]string) bool {
	var obj map[string]jsontext.Value
	if json.Unmarshal(body, &obj) != nil || obj == nil || len(obj) != len(fields) {
		return false
	}
	for k, v := range obj {
		switch fields[k] {
		case "string":
			if v.Kind() != jsontext.KindString {
				return false
			}
		case "boolean":
			if v.Kind() != jsontext.KindTrue && v.Kind() != jsontext.KindFalse {
				return false
			}
		case "integer":
			n, err := strconv.ParseInt(string(v), 10, 64)
			if err != nil || n < -9007199254740991 || n > 9007199254740991 {
				return false
			}
		default:
			return false
		}
	}
	return true
}

var errExpired = errors.New("expired hook")
var errReplay = errors.New("replayed hook")

// Reserve before sending. Even an interrupted POST may have started a task.
// Expire on traffic only, after the entire timestamp acceptance window.
func (h *handler) reserve(name, id string, signedAt int64) error {
	key := sha256.Sum256([]byte(name + "/" + id))
	return h.db.Update(func(tx *bbolt.Tx) error {
		seen, err := tx.CreateBucketIfNotExists([]byte("hooks.seen"))
		if err != nil {
			return err
		}
		expiry, err := tx.CreateBucketIfNotExists([]byte("hooks.expiry"))
		if err != nil {
			return err
		}
		now := time.Now()
		// Revalidate after acquiring the write lock, before evicting any
		// receipt. A request waiting for fsync may have aged out.
		if signedAt < now.Add(-skew).Unix() || signedAt > now.Add(skew).Unix() {
			return errExpired
		}
		c := expiry.Cursor()
		for k, _ := c.First(); k != nil && binary.BigEndian.Uint64(k) < uint64(now.Unix()); k, _ = c.First() {
			if err := seen.Delete(k[8:]); err != nil {
				return err
			}
			if err := c.Delete(); err != nil {
				return err
			}
		}
		if seen.Get(key[:]) != nil {
			return errReplay
		}
		if err := seen.Put(key[:], []byte{1}); err != nil {
			return err
		}
		until := binary.BigEndian.AppendUint64(nil, uint64(now.Add(2*skew).Unix()))
		return expiry.Put(append(until, key[:]...), nil)
	})
}
