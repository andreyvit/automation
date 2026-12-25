// Package t3 implements the paired-device side of T3 orchestration protocol 2.
// A Client may be shared across routes. Use one owner per private session file.
package t3

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
)

var (
	ErrAuth      = errors.New("T3 authentication failed")
	ErrProtocol  = errors.New("unexpected T3 protocol")
	ErrTransport = errors.New("T3 connection failed")
	ErrRejected  = errors.New("T3 rejected request")
)

const (
	bootstrapType = "urn:t3:params:oauth:token-type:environment-bootstrap"
	accessType    = "urn:ietf:params:oauth:token-type:access_token"
	scopes        = "orchestration:read orchestration:operate"
	tokenPath     = "/oauth/token"
	ticketPath    = "/api/auth/websocket-ticket/rpc"
)

type Client struct {
	base, file string
	http       *http.Client
	lock       chan struct{}
}

var _ bridge.Client = (*Client)(nil)

// New takes an HTTPS origin or loopback HTTP origin. Only Pair creates a session.
func New(baseURL, sessionFile string) (*Client, error) {
	u, err := url.Parse(baseURL)
	if err != nil || u.Hostname() == "" || u.User != nil ||
		(u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || sessionFile == "" {
		return nil, errors.New("expected T3 origin and session file")
	}
	host := strings.ToLower(u.Hostname())
	if u.Scheme != "https" && !(u.Scheme == "http" && (host == "localhost" || net.ParseIP(host).IsLoopback())) {
		return nil, errors.New("T3 requires HTTPS outside loopback")
	}
	port := u.Port()
	if (port == "443" && u.Scheme == "https") || (port == "80" && u.Scheme == "http") {
		port = ""
	}
	if port != "" {
		host = net.JoinHostPort(host, port)
	} else if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	return &Client{
		base: u.Scheme + "://" + host,
		file: sessionFile,
		lock: make(chan struct{}, 1),
		http: &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		}},
	}, nil
}

type session struct {
	Origin, Environment string
	Key                 []byte
	Token               string
	Expiry              time.Time
}

func (c *Client) save(s session) error {
	data, err := json.Marshal(s)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(c.file), ".pair-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), c.file)
}

// Pair exchanges an owner-issued one-time pairing token. The file stores only
// the renewable credential, its proof key, and the pinned origin and environment.
func (c *Client) Pair(ctx context.Context, token string) error {
	if strings.TrimSpace(token) == "" {
		return ErrAuth
	}
	select {
	case c.lock <- struct{}{}:
		defer func() { <-c.lock }()
	case <-ctx.Done():
		return ctx.Err()
	}
	id, err := c.environment(ctx)
	if err != nil {
		return err
	}
	if err = os.MkdirAll(filepath.Dir(c.file), 0700); err != nil {
		return err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	raw, err := key.Bytes()
	if err != nil {
		return err
	}
	s := session{Origin: c.base, Environment: id, Key: raw}
	return c.exchange(ctx, &s, bootstrapType, strings.TrimSpace(token))
}

func (c *Client) environment(ctx context.Context) (string, error) {
	var d struct {
		EnvironmentID                string
		OrchestrationProtocolVersion int
		Capabilities                 struct{ AccessTokenRenewal, AttachmentUploads bool }
	}
	if err := c.request(ctx, "GET", "/.well-known/t3/environment", nil, "", "", "", &d); err != nil {
		return "", err
	}
	if d.EnvironmentID == "" || d.OrchestrationProtocolVersion != 2 || !d.Capabilities.AccessTokenRenewal || !d.Capabilities.AttachmentUploads {
		return "", fmt.Errorf("%w: require v2, token renewal and uploads", ErrProtocol)
	}
	return d.EnvironmentID, nil
}

func (c *Client) exchange(ctx context.Context, s *session, kind, token string) error {
	proof, err := s.proof("POST", tokenPath, "")
	if err != nil {
		return err
	}
	form := url.Values{
		"grant_type":           {"urn:ietf:params:oauth:grant-type:token-exchange"},
		"subject_token":        {token},
		"subject_token_type":   {kind},
		"requested_token_type": {accessType},
	}
	if kind == bootstrapType {
		form.Set("scope", scopes)
		form.Set("client_label", "Automation Server")
		form.Set("client_device_type", "bot")
	}
	var result struct {
		Token  string `json:"access_token"`
		Type   string `json:"token_type"`
		Issued string `json:"issued_token_type"`
		TTL    int    `json:"expires_in"`
		Scope  string
	}
	now := time.Now()
	if err = c.request(ctx, "POST", tokenPath, strings.NewReader(form.Encode()), "application/x-www-form-urlencoded", proof, "", &result); err != nil {
		return err
	}
	if result.Type != "DPoP" || result.Issued != accessType || result.Token == "" || result.TTL <= 0 {
		return fmt.Errorf("%w: invalid token response", ErrProtocol)
	}
	for _, scope := range strings.Fields(scopes) {
		if !slices.Contains(strings.Fields(result.Scope), scope) {
			return fmt.Errorf("%w: missing %s", ErrAuth, scope)
		}
	}
	s.Token, s.Expiry = result.Token, now.Add(time.Duration(result.TTL)*time.Second)
	return c.save(*s)
}

// Serialize renewal across simultaneous callers, but never hold the lock for
// a subscription or while sending an album.
func (c *Client) credentials(ctx context.Context, env, rejected string) (session, error) {
	select {
	case c.lock <- struct{}{}:
		defer func() { <-c.lock }()
	case <-ctx.Done():
		return session{}, ctx.Err()
	}
	var s session
	info, err := os.Lstat(c.file)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return s, fmt.Errorf("%w: missing or unsafe session file", ErrAuth)
	}
	data, err := os.ReadFile(c.file)
	if err != nil || json.Unmarshal(data, &s) != nil || s.Token == "" || s.Origin != c.base || s.Environment != env {
		return session{}, fmt.Errorf("%w: invalid session or environment changed", ErrAuth)
	}
	if s.Token == rejected || time.Until(s.Expiry) < time.Minute {
		err = c.exchange(ctx, &s, accessType, s.Token)
	}
	return s, err
}

func (s session) proof(method, path, token string) (string, error) {
	key, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), s.Key)
	if err != nil {
		return "", fmt.Errorf("%w: invalid key", ErrAuth)
	}
	pub, err := key.PublicKey.Bytes()
	if err != nil {
		return "", err
	}
	encode := base64.RawURLEncoding.EncodeToString
	header, _ := json.Marshal(map[string]any{"typ": "dpop+jwt", "alg": "ES256", "jwk": map[string]string{
		"kty": "EC", "crv": "P-256", "x": encode(pub[1:33]), "y": encode(pub[33:]),
	}})
	claims := map[string]any{"htm": method, "htu": s.Origin + path, "iat": time.Now().Unix(), "jti": rand.Text()}
	if token != "" {
		sum := sha256.Sum256([]byte(token))
		claims["ath"] = encode(sum[:])
	}
	body, _ := json.Marshal(claims)
	input := encode(header) + "." + encode(body)
	hash := sha256.Sum256([]byte(input))
	r, v, err := ecdsa.Sign(rand.Reader, key, hash[:])
	if err != nil {
		return "", err
	}
	// T3's verifier expects a compact ES256 signature. Normalize S for
	// verifiers which reject the equivalent high-S representation.
	n := key.Curve.Params().N
	if v.Cmp(new(big.Int).Rsh(n, 1)) > 0 {
		v.Sub(n, v)
	}
	var sig [64]byte
	r.FillBytes(sig[:32])
	v.FillBytes(sig[32:])
	return input + "." + encode(sig[:]), nil
}

// Never propagate HTTP or socket error strings. URLs can contain tickets,
// proofs or signed upload paths, and errors may include request content.
func connectionError(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	return ErrTransport
}

func httpError(status int) error {
	kind := ErrProtocol
	switch {
	case status == 401 || status == 403:
		kind = ErrAuth
	case status == 429 || status >= 500:
		kind = ErrTransport
	}
	return fmt.Errorf("%w: HTTP %d", kind, status)
}

func (c *Client) request(ctx context.Context, method, path string, body io.Reader, contentType, proof, token string, out any) error {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, body)
	if err != nil {
		return ErrProtocol
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	if proof != "" {
		req.Header.Set("DPoP", proof)
	}
	if token != "" {
		req.Header.Set("Authorization", "DPoP "+token)
	}
	limit := int64(1 << 20)
	if strings.HasPrefix(path, "/api/orchestration/threads/") {
		req.Header.Set("x-t3-orchestration-protocol", "2")
		limit = 16 << 20
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return connectionError(ctx)
	}
	defer resp.Body.Close()
	if out == nil && resp.StatusCode == 204 {
		return nil
	}
	if resp.StatusCode != 200 || out == nil {
		return httpError(resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit))
	if err != nil {
		return connectionError(ctx)
	}
	if json.Unmarshal(data, out) != nil {
		return ErrProtocol
	}
	return nil
}

// PairedEnvironment reads the local pin without contacting a sleeping host.
func (c *Client) PairedEnvironment() string {
	info, err := os.Lstat(c.file)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return ""
	}
	data, err := os.ReadFile(c.file)
	var pin struct{ Origin, Environment string }
	if err != nil || json.Unmarshal(data, &pin) != nil || pin.Origin != c.base {
		return ""
	}
	return pin.Environment
}
