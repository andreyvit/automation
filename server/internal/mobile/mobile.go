// Package mobile serves the private phone API behind a tailnet TLS proxy.
package mobile

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	bolt "go.etcd.io/bbolt"
)

const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

var uuid = regexp.MustCompile("^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$")
var devices = []byte("mobile.devices")

// Bundle deliberately excludes the per-installation credential.
type Bundle struct {
	SkirosBaseURL string       `json:"skirosBaseURL"`
	ElevenLabsKey string       `json:"elevenLabsKey"`
	JevKey        string       `json:"jevKey"`
	MaxWords      int          `json:"maxWords"`
	Bots          []BotProfile `json:"bots"`
}

type BotProfile struct {
	RouteID    string `json:"routeId,omitempty"`
	ID         string `json:"id"`
	Name       string `json:"name"`
	VoiceID    string `json:"voiceId"`
	AccentHex  string `json:"accentHex"`
	TurnPolicy string `json:"turnPolicy"`
	Pinned     bool   `json:"pinned"`
}

type API struct {
	chiefRoute        string // Global callback destination, independent of phone visibility.
	routeKey          [32]byte
	pageEventsChanged chan struct{}

	wakeChanged     chan struct{}
	healthMu        sync.Mutex
	healthReceipts  *healthJournal
	push            pushService
	signal          stateSignal
	dir             string
	photos          photoRelay
	client          bridge.Client
	routes          map[string]string
	db              *bolt.DB
	bundle          Bundle
	now             func() time.Time
	mu              sync.Mutex
	code            string
	expires, locked time.Time
	failures        int
}

func New(db *bolt.DB, b Bundle, routes map[string]string, client bridge.Client) (*API, error) {
	u, err := url.Parse(b.SkirosBaseURL)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || strings.Trim(u.Path, "/") != "" {
		return nil, errors.New("invalid mobile origin")
	}
	if len(b.Bots) == 0 || b.MaxWords <= 0 || b.ElevenLabsKey == "" || b.JevKey == "" {
		return nil, errors.New("incomplete mobile config")
	}
	allowed, threads := map[string]string{}, map[string]bool{}
	for _, bot := range b.Bots {
		thread := routes[bot.ID]
		if bot.ID == "" || strings.TrimSpace(bot.ID) != bot.ID || strings.Contains(bot.ID, "/") || allowed[bot.ID] != "" || thread == "" || threads[thread] || strings.TrimSpace(bot.Name) == "" || (bot.TurnPolicy != "brisk" && bot.TurnPolicy != "patient") {
			return nil, errors.New("invalid or duplicate mobile bot")
		}
		allowed[bot.ID], threads[thread] = thread, true
	}
	if err := checkLegacyWake(db, time.Now()); err != nil {
		return nil, err
	}
	key, err := routeKey(db)
	if err != nil {
		return nil, err
	}
	return &API{
		routeKey:          key,
		chiefRoute:        routes["chief"],
		healthReceipts:    newHealthJournal(filepath.Join(filepath.Dir(db.Path()), "health-receipts")),
		pageEventsChanged: make(chan struct{}, 1), wakeChanged: make(chan struct{}, 1),
		db: db, routes: allowed, client: client, bundle: b, now: time.Now,
	}, nil
}

// Mint is called only from the private local socket. Restart discards any OTP.
func (a *API) Mint() string {
	var raw [8]byte
	rand.Read(raw[:])
	for i, v := range raw {
		raw[i] = alphabet[v&31]
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.code = string(raw[:])
	a.expires = a.now().Add(120 * time.Second)
	a.failures = 0
	a.locked = time.Time{}
	return a.code[:4] + "-" + a.code[4:]
}

func reply(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, status int, code string) {
	reply(w, status, map[string]any{"error": map[string]string{"code": code, "message": strings.ReplaceAll(code, "_", " ")}})
}

func (a *API) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("PUT /v1/health/days/{day}", a.putHealthDay)
	mux.HandleFunc("PUT /v1/mobile/devices/{id}", a.registerPush)
	mux.HandleFunc("POST /v1/mobile/page", a.page)
	mux.HandleFunc("POST /v1/mobile/page/status", a.pageStatus)
	mux.HandleFunc("POST /v1/mobile/page/cancel", a.cancelPage)
	mux.HandleFunc("POST /v1/mobile/page/respond", a.respondPage)
	mux.HandleFunc("POST /v1/mobile/wake/ack", a.ackWake)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		reply(w, 200, map[string]string{"status": "ok", "time": a.now().UTC().Format(time.RFC3339)})
	})
	mux.HandleFunc("GET /v1/mobile/photo-requests", a.pollPhotos)
	mux.HandleFunc("POST /v1/mobile/photo-replies", a.replyPhotos)
	mux.HandleFunc("POST /v1/mobile/enroll", a.enroll)
	mux.HandleFunc("GET /v1/mobile/config", a.config)
	mux.HandleFunc("GET /v1/mobile/state", a.watch)
	mux.HandleFunc("PATCH /v1/mobile/state", a.patch)
	mux.HandleFunc("GET /v1/mobile/bots/{bot}/messages", a.history)
	mux.HandleFunc("POST /v1/mobile/bots/{bot}/answer", a.answerQuestion)
	mux.HandleFunc("GET /v1/mobile/bots/{bot}/messages/live", a.liveHistory)
	mux.HandleFunc("POST /v1/mobile/bots/{bot}/messages", a.submit)
	mux.HandleFunc("GET /v1/mobile/bots/{bot}/runs/{run}", a.stream)
	return mux
}

func (a *API) enroll(w http.ResponseWriter, r *http.Request) {
	var req struct{ Code, InstallationID, DeviceName string }
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096))
	d.DisallowUnknownFields()
	if len(r.Header.Values("Authorization")) != 0 || d.Decode(&req) != nil || d.Decode(new(any)) != io.EOF || !uuid.MatchString(req.InstallationID) || strings.TrimSpace(req.DeviceName) == "" {
		fail(w, 422, "invalid_request")
		return
	}
	code := strings.NewReplacer("-", "", " ", "", "\t", "", "\n", "", "\r", "").Replace(req.Code)
	if len(code) != 8 || strings.IndexFunc(code, func(c rune) bool { return c > 127 || !strings.ContainsRune(alphabet+strings.ToLower(alphabet), c) }) >= 0 {
		fail(w, 422, "invalid_request")
		return
	}
	token, status, reason, delay := a.redeem(strings.ToUpper(code), strings.ToLower(req.InstallationID))
	if delay > 0 {
		w.Header().Set("Retry-After", strconv.Itoa(delay))
	}
	if status != 200 {
		fail(w, status, reason)
		return
	}
	reply(w, 200, map[string]string{"installationID": req.InstallationID, "skirosToken": token})
}

// Serialize consumption with token replacement. Never hold the lock during network I/O.
func (a *API) redeem(code, id string) (string, int, string, int) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := a.now()
	if now.Before(a.locked) {
		return "", 429, "rate_limited", int(a.locked.Sub(now).Seconds()) + 1
	}
	if a.code == "" || !now.Before(a.expires) {
		return "", 401, "expired_code", 0
	}
	if subtle.ConstantTimeCompare([]byte(code), []byte(a.code)) != 1 {
		a.failures++
		if a.failures >= 5 {
			a.code = ""
			a.locked = now.Add(time.Minute)
			return "", 429, "rate_limited", 60
		}
		return "", 401, "invalid_code", 0
	}
	var raw [32]byte
	rand.Read(raw[:])
	token := hex.EncodeToString(raw[:])
	hash := sha256.Sum256([]byte(token))
	err := a.db.Update(func(tx *bolt.Tx) error {
		b, err := tx.CreateBucketIfNotExists(devices)
		if err != nil {
			return err
		}
		return b.Put([]byte(id), hash[:])
	})
	if err != nil {
		return "", 500, "storage_error", 0
	}
	a.code = ""
	return token, 200, "", 0
}

func (a *API) authenticate(w http.ResponseWriter, r *http.Request) string {
	if a.isSender(r) {
		fail(w, 403, "forbidden")
		return ""
	}
	device, err := a.lookup(r)
	if err != nil {
		fail(w, 500, "storage_error")
		return ""
	}
	if device == "" {
		fail(w, 401, "invalid_token")
	}
	return device
}
func (a *API) stillEnrolled(r *http.Request, id string) bool {
	current, err := a.lookup(r)
	return err == nil && current == id
}
func (a *API) lookup(r *http.Request) (string, error) {
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok || len(r.Header.Values("Authorization")) != 1 || len(token) != 64 {
		return "", nil
	}
	hash := sha256.Sum256([]byte(token))
	var installation string
	err := a.db.View(func(tx *bolt.Tx) error {
		b := tx.Bucket(devices)
		if b == nil {
			return nil
		}
		return b.ForEach(func(k, v []byte) error {
			if subtle.ConstantTimeCompare(hash[:], v) == 1 {
				installation = string(k)
			}
			return nil
		})
	})
	return installation, err
}

func (a *API) config(w http.ResponseWriter, r *http.Request) {
	if a.authenticate(w, r) == "" {
		return
	}
	token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	bundle := a.bundle
	bundle.Bots = append([]BotProfile(nil), bundle.Bots...)
	for i := range bundle.Bots {
		bot := &bundle.Bots[i]
		bot.RouteID = a.routeID(bot.ID, a.routes[bot.ID])
	}
	reply(w, 200, struct {
		Bundle
		Token string `json:"skirosToken"`
	}{bundle, token})
}
