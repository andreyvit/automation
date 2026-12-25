package mobile

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"

	bolt "go.etcd.io/bbolt"
)

// A local random key keeps even guessable destination names opaque. A
// replacement database invalidates pending pins instead of inheriting them.
func routeKey(db *bolt.DB) (key [32]byte, err error) {
	err = db.Update(func(tx *bolt.Tx) error {
		b, err := tx.CreateBucketIfNotExists([]byte("mobile.routeIdentity"))
		if err != nil {
			return err
		}
		k := []byte("v1")
		if stored := b.Get(k); stored != nil {
			if len(stored) != len(key) {
				return errors.New("invalid route identity key")
			}
			copy(key[:], stored)
			return nil
		}
		rand.Read(key[:])
		return b.Put(k, key[:])
	})
	return
}

func (a *API) routeID(bot, target string) string {
	// Production destinations also pin the paired environment, including
	// for a local thread or when a host is re-paired at the same address.
	var environment string
	if d, ok := a.client.(interface{ RouteEnvironment(string) string }); ok {
		environment = d.RouteEnvironment(target)
		if environment == "" {
			return "" // No pin until that host is paired.
		}
	}
	mac := hmac.New(sha256.New, a.routeKey[:])
	data, _ := json.Marshal([]string{bot, target, environment})
	mac.Write(data)
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

type routePin string

func (p *routePin) UnmarshalJSON(raw []byte) error {
	var s string
	if *p != "" || json.Unmarshal(raw, &s) != nil || len(s) != 43 {
		return errors.New("invalid routeId")
	}
	if b, err := base64.RawURLEncoding.Strict().DecodeString(s); err != nil || len(b) != sha256.Size {
		return errors.New("invalid routeId")
	}
	*p = routePin(s)
	return nil
}
