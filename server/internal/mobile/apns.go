package mobile

import (
	"bytes"
	"context"
	"crypto/elliptic"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

// Access serialized by pushService.mu. Reload on expiry or after a missing key.
type provider struct {
	dir     string
	client  *http.Client
	token   string
	expires time.Time
}

func (p *provider) authorize(now time.Time) error {
	if now.Before(p.expires) {
		return nil
	}
	raw, err := os.ReadFile(filepath.Join(p.dir, "apns.json"))
	if err != nil {
		return err
	}
	var cfg struct{ KeyID, TeamID string }
	if json.Unmarshal(raw, &cfg) != nil || !nonempty(cfg.KeyID, cfg.TeamID) {
		return errors.New("missing APNs key or team ID")
	}
	pem, err := os.ReadFile(filepath.Join(p.dir, "apns.p8"))
	if err != nil {
		return err
	}
	key, err := jwt.ParseECPrivateKeyFromPEM(pem)
	if err != nil || key.Curve != elliptic.P256() {
		return errors.New("invalid APNs key")
	}
	t := jwt.NewWithClaims(jwt.SigningMethodES256, jwt.MapClaims{"iss": cfg.TeamID, "iat": now.Unix()})
	t.Header["kid"] = cfg.KeyID
	p.token, err = t.SignedString(key)
	if err == nil {
		p.expires = now.Add(45 * time.Minute)
	}
	return err
}
func (p *provider) send(ctx context.Context, d registration, v Alert, payload []byte) Result {
	now := time.Now().UTC()
	if d.BundleID != "com.tarantsov.automation.mobile" || p.authorize(now) != nil {
		return Result{Status: "apns_unreachable"}
	}
	host := "api.push.apple.com"
	if d.APNSEnvironment == "sandbox" {
		host = "api.sandbox.push.apple.com"
	}
	req, err := http.NewRequestWithContext(ctx, "POST", "https://"+host+"/3/device/"+d.DeviceToken, bytes.NewReader(payload))
	if err != nil {
		return Result{Status: "apns_unreachable"}
	}
	req.Header.Set("Authorization", "bearer "+p.token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("apns-topic", d.BundleID)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-expiration", strconv.FormatInt(now.Unix()+int64(v.TTL), 10))
	req.Header.Set("apns-collapse-id", v.AlertID)
	resp, err := p.client.Do(req)
	if err != nil {
		return Result{Status: "apns_unreachable"}
	}
	defer resp.Body.Close()
	res := Result{Status: "apns_rejected", APNSID: resp.Header.Get("apns-id")}
	if resp.StatusCode == 200 {
		at := time.Now().UTC()
		res.Status = "accepted_by_apns"
		res.AcceptedAt = &at
		return res
	}
	var failure struct{ Reason string }
	_ = json.NewDecoder(resp.Body).Decode(&failure)
	if resp.StatusCode == 410 || failure.Reason == "BadDeviceToken" {
		res.Status = "unregistered_token"
	}
	if failure.Reason == "ExpiredProviderToken" {
		p.expires = time.Time{}
	}
	return res
}
