package mobile

import (
	"bytes"
	"context"
	"encoding/json"
	"image/jpeg"
	"io"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	bolt "go.etcd.io/bbolt"
)

type photoRequest struct {
	Type   string `json:"type,omitempty"`
	URL    string `json:"url,omitempty"`
	ID     string `json:"requestId"`
	Limit  int    `json:"limit,omitempty"`
	Asset  string `json:"assetId,omitempty"`
	Pixels int    `json:"maxPixel,omitempty"`
}
type Asset struct {
	ID         string    `json:"id"`
	Created    time.Time `json:"createdAt"`
	Screenshot bool      `json:"screenshot"`
	JPEG       []byte    `json:"jpegBase64"`
}
type PhotoReply struct {
	Status string  `json:"status,omitempty"`
	ID     string  `json:"requestId"`
	Assets []Asset `json:"assets"`
	Error  string  `json:"error,omitempty"`
}
type exchange struct {
	photoRequest
	key, device string
	sent        bool
	answer      chan PhotoReply
}
type photoRelay struct {
	sync.Mutex
	pending  *exchange
	changed  chan struct{}
	selected map[string]string
}

func (a *API) phoneRun(key string) (rec receipt, ok bool) {
	if len(key) != 64 {
		return
	}
	err := a.db.View(func(tx *bolt.Tx) error { var err error; rec, err = loadReceipt(tx, key); return err })
	return rec, err == nil && rec.Thread != "" && rec.Thread == a.routes[rec.Bot] && rec.Run != "" && (rec.ProbeVoice || rec.Bot == "chief" && rec.PhotoRequested)
}

func (a *API) pollPhotos(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	device := a.authenticate(w, r)
	if device == "" {
		return
	}
	key := r.URL.Query().Get("runId")
	rec, ok := a.phoneRun(key)
	probes := r.Header.Get("X-Mobile-Probes") == "1"
	if !ok || rec.Installation != device || (!probes && !rec.PhotoRequested) {
		fail(w, 404, "unknown_run")
		return
	}
	timer := time.NewTimer(10 * time.Second)
	defer timer.Stop()
	p := &a.photos
	for {
		if !a.stillEnrolled(r, device) {
			fail(w, 401, "invalid_token")
			return
		}
		p.Lock()
		x := p.pending
		if x != nil && x.key == key && !x.sent && (x.Type == "" || probes) {
			x.sent = true
			p.Unlock()
			reply(w, 200, x.photoRequest)
			return
		}
		if p.changed == nil {
			p.changed = make(chan struct{})
		}
		wake := p.changed
		p.Unlock()
		select {
		case <-wake:
		case <-timer.C:
			w.WriteHeader(204)
			return
		case <-r.Context().Done():
			return
		}
	}
}

func (a *API) replyPhotos(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	device := a.authenticate(w, r)
	if device == "" {
		return
	}
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<20))
	d.DisallowUnknownFields()
	var b PhotoReply
	if d.Decode(&b) != nil || d.Decode(new(any)) != io.EOF {
		fail(w, 422, "invalid_reply")
		return
	}
	p := &a.photos
	p.Lock()
	defer p.Unlock()
	x := p.pending
	if x == nil || x.ID != b.ID || !x.sent || x.device != device || !a.stillEnrolled(r, device) {
		fail(w, 404, "unknown_request")
		return
	}
	if x.Type == "canOpenURL" {
		if len(b.Assets) != 0 || b.Error != "" || (b.Status != "available" && b.Status != "unavailable" && b.Status != "unknown") {
			fail(w, 422, "invalid_probe")
			return
		}
	} else if b.Status != "" {
		fail(w, 422, "invalid_reply")
		return
	} else if b.Error != "" {
		b = PhotoReply{Error: "phone unavailable"}
	} else {
		if len(b.Assets) > max(1, x.Limit) {
			fail(w, 422, "too_many_assets")
			return
		}
		for _, v := range b.Assets {
			cfg, err := jpeg.DecodeConfig(bytes.NewReader(v.JPEG))
			if err != nil || cfg.Width > x.Pixels || cfg.Height > x.Pixels || v.ID == "" || len(v.ID) > 256 || v.Created.IsZero() || (x.Asset != "" && v.ID != x.Asset) {
				fail(w, 422, "invalid_asset")
				return
			}
		}
	}
	x.sent = false
	x.answer <- b
	p.pending = nil
	w.WriteHeader(204)
}

func (a *API) fetch(ctx context.Context, c bridge.PhotoCall) PhotoReply {
	denied := PhotoReply{Error: "photos unavailable"}
	rec, ok := a.phoneRun(c.RunKey)
	if c.URL != "" {
		if !rec.ProbeVoice || !bridge.SafeLink(c.URL) || c.AssetID != "" || c.Limit != 0 || c.MaxPixel != 0 {
			return denied
		}
	} else if !rec.PhotoRequested || rec.Bot != "chief" {
		return denied
	}
	v, valid := a.client.(bridge.PhotoVerifier)
	if !ok || !valid || c.Limit < 0 || c.Limit > 10 || c.MaxPixel < 0 || c.MaxPixel > 1600 || !v.PhotoActive(ctx, rec.Thread, rec.Run, c) {
		return denied
	}
	p := &a.photos
	x := &exchange{photoRequest: photoRequest{ID: randomID(), Limit: c.Limit, Pixels: 320}, key: c.RunKey, device: rec.Installation, answer: make(chan PhotoReply, 1)}
	p.Lock()
	if p.pending != nil {
		p.Unlock()
		return denied
	}
	if c.URL != "" {
		x.Type = "canOpenURL"
		x.URL = c.URL
		x.Pixels = 0
	} else if c.AssetID != "" {
		x.Asset = p.selected[c.RunKey+"/"+c.AssetID]
		if x.Asset == "" {
			p.Unlock()
			return denied
		}
		x.Pixels = max(64, c.MaxPixel)
		if c.MaxPixel == 0 {
			x.Pixels = 1600
		}
	} else if x.Limit == 0 {
		x.Limit = 6
	}
	p.pending = x
	if p.changed != nil {
		close(p.changed)
		p.changed = nil
	}
	p.Unlock()
	defer func() {
		p.Lock()
		if p.pending == x {
			p.pending = nil
		}
		p.Unlock()
	}()
	select {
	case <-ctx.Done():
		return denied
	case b := <-x.answer:
		if b.Error != "" || !v.PhotoActive(ctx, rec.Thread, rec.Run, c) {
			return denied
		}
		p.Lock()
		defer p.Unlock()
		if c.URL != "" {
			return b
		}
		if p.selected == nil {
			p.selected = map[string]string{}
		}
		for i := range b.Assets {
			asset := &b.Assets[i]
			if x.Asset != "" {
				asset.ID = c.AssetID
				continue
			}
			id := randomID()
			key := c.RunKey + "/" + id
			p.selected[key] = asset.ID
			asset.ID = id
			time.AfterFunc(10*time.Minute, func() { p.Lock(); delete(p.selected, key); p.Unlock() })
		}
		return b
	}
}

func (a *API) ServePhotos(l net.Listener) error {
	for {
		conn, err := l.Accept()
		if err != nil {
			return err
		}
		go func() {
			defer conn.Close()
			conn.SetDeadline(time.Now().Add(32 * time.Second))
			ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			defer cancel()
			var c bridge.PhotoCall
			if json.NewDecoder(io.LimitReader(conn, 32<<10)).Decode(&c) != nil {
				return
			}
			go func() { var one [1]byte; conn.Read(one[:]); cancel() }()
			json.NewEncoder(conn).Encode(a.fetch(ctx, c))
		}()
	}
}
