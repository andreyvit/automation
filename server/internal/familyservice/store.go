// Package familyservice owns the family bot's private queue and bedtime state.
package familyservice

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/familyagent"
	"github.com/andreyvit/automation/server/internal/familymac"
	"github.com/andreyvit/automation/server/internal/familynight"
	"github.com/andreyvit/automation/server/internal/familytg"
	bolt "go.etcd.io/bbolt"
)

type Telegram interface {
	Poll(context.Context, int64) ([]familytg.Update, error)
	Prepare(context.Context, familytg.Update) (bridge.Message, error)
	Send(context.Context, string, string, [][]familytg.Button) (int64, error)
	Answer(context.Context, string, string) error
	Clear(context.Context, string, int64) error
}

type Agent interface {
	bridge.Client
	CheckThread(context.Context, string) error
}

type Service struct {
	now                     func() time.Time
	cutoff, started         time.Time
	db                      *bolt.DB
	show                    func(context.Context, string) (bool, error)
	tg                      Telegram
	agent                   Agent
	thread                  string
	cleanup, wake, schedule chan struct{}
}

type Config struct {
	MemberName                                               string
	QuarantineBefore                                         time.Time
	StateFile, RulesFile, SpecFile, TokenFile, ScribeKeyFile string
	MemberID, OwnerID, InitialOffset                         int64
	InitialNight                                             familynight.State
	Thread, T3URL, T3CredentialFile                          string
}

type state struct {
	ChatEnabled            bool
	EnabledSince           time.Time
	LastHolding            time.Time
	Offset                 int64
	AttemptedNight         string
	MemberID, OwnerID      int64
	Thread                 string
	Active                 familyagent.Context
	Pending                *familyagent.Proposal
	ProposedAt, ApprovedAt time.Time
	ApprovedDigest         string
	DiscardedOwner         uint64
}

type job struct {
	SendRetries int
	RetryAt     time.Time
	Update      familytg.Update
	Input       familyagent.Context
	Message     bridge.Message
	RunID       string
	Actions     []familyagent.Action
	Ready       bool
}

var (
	meta       = []byte("state")
	inbox      = []byte("inbox")
	archive    = []byte("history")
	quarantine = []byte("quarantine")
	bindings   = []byte("buttons")
	invalid    = errors.New("invalid family configuration or state")
)

func Private(path string) ([]byte, error) {
	info, err := os.Lstat(path)
	if err != nil || !filepath.IsAbs(path) || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		return nil, invalid
	}
	return os.ReadFile(path)
}

func CheckDir(path string) error {
	info, err := os.Lstat(filepath.Dir(path))
	if err != nil || !filepath.IsAbs(path) || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return invalid
	}
	return nil
}

func Open(c Config, tg Telegram, agent Agent) (*Service, error) {
	if CheckDir(c.StateFile) != nil || c.InitialOffset < 0 || c.MemberID <= 0 || c.OwnerID <= 0 || c.OwnerID == c.MemberID {
		return nil, invalid
	}
	if info, err := os.Lstat(c.StateFile); err == nil && (!info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0) {
		return nil, invalid
	}
	db, err := bolt.Open(c.StateFile, 0600, &bolt.Options{Timeout: time.Second})
	if err != nil {
		return nil, err
	}
	s := &Service{
		now: time.Now, cutoff: c.QuarantineBefore, started: time.Now().UTC().Truncate(time.Second),
		show: familymac.Show, db: db, tg: tg, agent: agent, thread: c.Thread,
		cleanup: make(chan struct{}, 1), wake: make(chan struct{}, 1), schedule: make(chan struct{}, 1),
	}
	err = db.Update(func(tx *bolt.Tx) error {
		for _, name := range [][]byte{meta, inbox, bindings, archive, quarantine} {
			if _, err := tx.CreateBucketIfNotExists(name); err != nil {
				return err
			}
		}
		var st state
		if raw := tx.Bucket(meta).Get(meta); raw != nil {
			if json.Unmarshal(raw, &st) != nil || st.MemberID != c.MemberID || st.OwnerID != c.OwnerID {
				return invalid
			}
		} else {
			spec, e := Private(c.SpecFile)
			if e != nil || strings.TrimSpace(string(spec)) == "" {
				return invalid
			}
			rules, e := Private(c.RulesFile)
			if e != nil || json.Unmarshal(rules, &st.Active.Rules) != nil {
				return invalid
			}
			st.MemberID, st.OwnerID = c.MemberID, c.OwnerID
			st.Active.Spec, st.Active.Revision = string(spec), 1
			st.Active.State, st.Offset = c.InitialNight, c.InitialOffset
		}
		st.ChatEnabled = false
		if st.Thread != "" && st.Thread != c.Thread {
			// A changed destination must never receive this database's traffic.
			s.agent = nil
		}
		disabled := c.Thread == "" || s.agent == nil
		if disabled {
			st.EnabledSince = time.Time{}
		}
		if _, err := expire(tx, s.now(), disabled || st.EnabledSince.IsZero()); err != nil {
			return err
		}
		st.Active.MemberName = c.MemberName
		if st.Active.Rules.Validate() != nil {
			return invalid
		}
		return put(tx.Bucket(meta), meta, st)
	})
	if err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Service) Close() error { return s.db.Close() }

func put(b *bolt.Bucket, k []byte, v any) error {
	raw, e := json.Marshal(v)
	if e != nil {
		return e
	}
	if bytes.Equal(b.Get(k), raw) {
		return nil
	}
	return b.Put(k, raw)
}

func (s *Service) change(fn func(*state, *bolt.Tx) error) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(meta)
		var st state
		if e := json.Unmarshal(b.Get(meta), &st); e != nil {
			return e
		}
		if e := fn(&st, tx); e != nil {
			return e
		}
		return put(b, meta, st)
	})
}

func signal(ch chan struct{}) {
	select {
	case ch <- struct{}{}:
	default:
	}
}

type Review struct {
	NextOffset             int64
	Queued                 int
	ChatEnabled            bool
	AttemptedNight         string
	Active                 familyagent.Context
	Pending                *familyagent.Proposal
	ProposedAt, ApprovedAt time.Time
	ApprovedDigest         string
	DiscardedOwner         uint64
	Digest                 string
	Quarantined            []familytg.Update
	History                []json.RawMessage
}

func (s *Service) Review(revision uint64, digest string) (Review, error) {
	var out Review
	err := s.change(func(st *state, tx *bolt.Tx) error {
		p := st.Pending
		if p != nil {
			raw, e := json.Marshal(p)
			if e != nil {
				return e
			}
			out.Digest = fmt.Sprintf("%x", sha256.Sum256(raw))
		}
		if digest != "" {
			if p == nil || time.Since(st.ProposedAt) > 7*24*time.Hour || p.Revision != revision || st.ProposedAt.IsZero() || revision != st.Active.Revision || digest != out.Digest || p.Rules.Validate() != nil {
				return invalid
			}
			if e := put(tx.Bucket(archive), key(int64(revision)), Review{Active: st.Active, ApprovedAt: st.ApprovedAt, ApprovedDigest: st.ApprovedDigest}); e != nil {
				return e
			}
			st.Active.Spec, st.Active.Rules = p.Spec, p.Rules
			st.Active.Revision++
			st.ApprovedAt, st.ApprovedDigest = time.Now().UTC(), digest
			st.ProposedAt = time.Time{}
			st.Pending = nil
			out.Digest = ""
		}
		out.NextOffset, out.Queued = st.Offset, tx.Bucket(inbox).Stats().KeyN
		out.ChatEnabled = st.ChatEnabled
		out.AttemptedNight = st.AttemptedNight
		out.DiscardedOwner = st.DiscardedOwner
		if err := tx.Bucket(quarantine).ForEach(func(_, v []byte) error {
			var u familytg.Update
			if e := json.Unmarshal(v, &u); e != nil {
				return e
			}
			out.Quarantined = append(out.Quarantined, u)
			return nil
		}); err != nil {
			return err
		}
		if err := tx.Bucket(archive).ForEach(func(_, v []byte) error {
			out.History = append(out.History, json.RawMessage(slices.Clone(v)))
			return nil
		}); err != nil {
			return err
		}
		out.Active, out.Pending = st.Active, st.Pending
		out.ProposedAt, out.ApprovedAt, out.ApprovedDigest = st.ProposedAt, st.ApprovedAt, st.ApprovedDigest
		return nil
	})
	if err == nil && digest != "" {
		signal(s.schedule)
	}
	return out, err
}
