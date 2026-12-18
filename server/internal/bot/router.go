// Package bot binds Telegram updates to destinations before any asynchronous work.
package bot

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/andreyvit/automation/server/internal/bridge"
	"github.com/andreyvit/automation/server/internal/telegram"
	bolt "go.etcd.io/bbolt"
)

type Config struct {
	Owner  int64
	Routes map[string]string // command without slash -> T3 thread
	Live   bool
}

var (
	state   = []byte("bot")
	jobs    = []byte("jobs")
	replies = []byte("replies")
	albums  = []byte("albums")
	offset  = []byte("offset")
	active  = []byte("active")
)

type job struct {
	Route           string
	Updates         []telegram.Update
	Ready           *bridge.Message
	Run             string
	Notice          string
	After, Deadline time.Time
	Sending         bool
}

func key(n int64) []byte { return binary.BigEndian.AppendUint64(nil, uint64(n)) }
func number(b []byte) int64 {
	if len(b) == 0 {
		return 0
	}
	return int64(binary.BigEndian.Uint64(b))
}
func save(b *bolt.Bucket, k []byte, j job) error {
	data, err := json.Marshal(j)
	if err != nil {
		return err
	}
	return b.Put(k, data)
}

func (c Config) init(db *bolt.DB) error { return db.Update(c.bind) }

func (c Config) bind(tx *bolt.Tx) error {
	if c.Owner <= 0 || c.Routes["chief"] == "" || c.Routes["therapy"] == "" {
		return errors.New("owner, chief and therapy required")
	}
	seen := map[string]bool{}
	for name, id := range c.Routes {
		if name == "" || name == "where" || len(name) > 32 || id == "" || seen[id] || strings.Trim(name, "abcdefghijklmnopqrstuvwxyz0123456789_") != "" {
			return errors.New("invalid or duplicate route")
		}
		seen[id] = true
	}
	for _, name := range [][]byte{state, jobs, replies, albums} {
		if _, err := tx.CreateBucketIfNotExists(name); err != nil {
			return err
		}
	}
	// Changing test/live destinations must never redirect old work or quoted replies.
	b := tx.Bucket(state)
	config, _ := json.Marshal(c)
	previous := b.Get([]byte("binding"))
	if previous != nil && string(previous) != string(config) {
		return errors.New("route binding changed: drain and explicitly rebind")
	}
	return b.Put([]byte("binding"), config)
}

func (c Config) route(tx *bolt.Tx, u *telegram.Update) (string, string, error) {
	b := tx.Bucket(state)
	current := string(b.Get(active))
	if current == "" {
		current = "chief"
	}
	reject := func(reason string) (string, string, error) { return current, reason + " Current: /" + current, nil }
	if u.Unsupported {
		return reject("Unsupported message. Use text, voice or photos.")
	}
	text := strings.TrimSpace(u.Text)
	cmd := ""
	if strings.HasPrefix(text, "/") {
		word := strings.Fields(text)[0]
		cmd = word[1:]
		if cmd == "where" && text == word && u.PhotoID == "" && u.VoiceID == "" {
			return reject("Destination.")
		}
		if c.Routes[cmd] == "" {
			return reject("Unknown command.")
		}
		text = strings.TrimSpace(text[len(word):])
	}
	target := current
	if u.ReplyTo != 0 {
		target = string(tx.Bucket(replies).Get(key(u.ReplyTo)))
		if target == "" || (cmd != "" && cmd != target) {
			return reject("Ambiguous reply. Send a new message with a destination.")
		}
	}
	if cmd != "" {
		target = cmd
		if err := b.Put(active, []byte(target)); err != nil {
			return "", "", err
		}
		u.Text = text
		if text == "" && u.PhotoID == "" && u.VoiceID == "" {
			return target, "Switched to /" + target, nil
		}
	}
	return target, "", nil
}

func (c Config) intake(db *bolt.DB, batch []telegram.Update, now time.Time) (int64, error) {
	var next int64
	err := db.Update(func(tx *bolt.Tx) error {
		if now.IsZero() {
			now = time.Now()
		}
		b := tx.Bucket(state)
		q := tx.Bucket(jobs)
		groups := tx.Bucket(albums)
		next = number(b.Get(offset))
		for _, u := range batch {
			if u.ID < next {
				continue
			}
			next = u.ID + 1
			if !u.Private || u.Chat != c.Owner || u.Sender != c.Owner {
				continue
			}
			k := key(u.ID)
			j := job{Deadline: now.Add(5 * time.Minute)}
			if u.Album != "" {
				if old := groups.Get([]byte(u.Album)); old != nil {
					var first job
					if raw := q.Get(old); raw != nil {
						if err := json.Unmarshal(raw, &first); err != nil {
							return err
						}
					}
					if now.Before(first.After) {
						// Never dispatch part of an album if a later caption
						// or reply casts doubt on its original destination.
						conflict := u.ReplyTo != 0 && u.ReplyTo != first.Updates[0].ReplyTo
						if u.Unsupported || u.PhotoID == "" || strings.HasPrefix(strings.TrimSpace(u.Text), "/") || conflict || len(first.Updates) >= 10 {
							first = job{Notice: "Ambiguous album. Switch destination first and resend."}
						} else {
							first.Updates = append(first.Updates, u)
							first.After = now.Add(time.Second)
						}
						if err := save(q, old, first); err != nil {
							return err
						}
						continue
					}
					j.Route = ""
					j.Notice = "Late or conflicting album item. Please resend separately."
				}
			}
			if j.Notice == "" {
				var err error
				j.Route, j.Notice, err = c.route(tx, &u)
				if err != nil {
					return err
				}
				if j.Notice == "" {
					j.Updates = []telegram.Update{u}
					if u.Album != "" {
						j.After = now.Add(time.Second)
					}
				}
				// Remember rejected groups too, or a later item could reach
				// the active thread after an invalid command on item one.
				if u.Album != "" {
					if err := groups.Put([]byte(u.Album), k); err != nil {
						return err
					}
				}
			}
			if err := save(q, k, j); err != nil {
				return err
			}
		}
		return b.Put(offset, key(next))
	})
	return next, err
}

func (c Config) messageID(id int64) string {
	return fmt.Sprintf("tg-%d-%s", c.Owner, strconv.FormatInt(id, 10))
}

// Rebind changes destinations only while stopped and drained. Keep the Telegram
// offset and hook replay ledger. Old replies must never point at a new thread.
func (c Config) Rebind(db *bolt.DB) error {
	return db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(state)
		if b == nil {
			return errors.New("no existing binding")
		}
		var old Config
		if json.Unmarshal(b.Get([]byte("binding")), &old) != nil || old.Owner != c.Owner {
			return errors.New("cannot change owner")
		}
		if k, _ := tx.Bucket(jobs).Cursor().First(); k != nil {
			return errors.New("drain pending deliveries before rebinding")
		}
		if err := tx.DeleteBucket(replies); err != nil {
			return err
		}
		if err := b.Delete(active); err != nil {
			return err
		}
		if err := b.Delete([]byte("binding")); err != nil {
			return err
		}
		return c.bind(tx)
	})
}
