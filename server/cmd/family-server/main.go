// family-server has one Telegram consumer, one optional thread and no TCP listener.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
	_ "time/tzdata"

	"github.com/andreyvit/automation/server/internal/familyservice"
	"github.com/andreyvit/automation/server/internal/familytg"
	"github.com/andreyvit/automation/server/internal/t3"
	"golang.org/x/sync/errgroup"
)

type request struct {
	Revision uint64
	Digest   string
}

var invalid = errors.New("invalid private family settings")

func main() {
	if err := run(); err != nil {
		if errors.Is(err, familytg.ErrConflict) {
			log.Print("Telegram poll conflict. Stop the competing consumer before restarting.")
			os.Exit(78)
		}
		log.Fatal("family-server failed. Check private files, settings and state.")
	}
}

func run() error {
	file := flag.String("config", "", "absolute path to private JSON config")
	inspect := flag.Bool("inspect", false, "print private settings, history and quarantine")
	var q request
	flag.StringVar(&q.Digest, "approve", "", "proposal digest after Panel review")
	flag.Uint64Var(&q.Revision, "revision", 0, "expected active revision")
	flag.Parse()
	var c familyservice.Config
	raw, e := familyservice.Private(*file)
	if e != nil {
		return e
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if d.Decode(&c) != nil || d.Decode(new(any)) != io.EOF || familyservice.CheckDir(c.StateFile) != nil {
		return invalid
	}
	socket := c.StateFile + ".sock"
	if *inspect || q.Digest != "" || q.Revision != 0 {
		if *inspect && (q.Digest != "" || q.Revision != 0) || !*inspect && (q.Digest == "" || q.Revision == 0) {
			return invalid
		}
		return review(socket, q)
	}
	token, e := familyservice.Private(c.TokenFile)
	if e != nil {
		return e
	}
	var key []byte
	if c.ScribeKeyFile != "" {
		key, e = familyservice.Private(c.ScribeKeyFile)
		if e != nil {
			return e
		}
	}
	tg, e := familytg.New(strings.TrimSpace(string(token)), c.MemberID, c.OwnerID, strings.TrimSpace(string(key)))
	if e != nil {
		return e
	}
	agent := familyClient(c)
	if c.Thread != "" && agent == nil {
		log.Print("Invalid family T3 origin or private session. Chat disabled.")
	}
	s, e := familyservice.Open(c, tg, agent)
	if e != nil {
		return e
	}
	defer s.Close()
	// The database lock grants exclusive ownership of the control socket.
	if info, e := os.Lstat(socket); e == nil && info.Mode()&os.ModeSocket != 0 {
		if e = os.Remove(socket); e != nil {
			return e
		}
	}
	l, e := net.Listen("unix", socket)
	if e != nil {
		return e
	}
	defer l.Close()
	if e = os.Chmod(socket, 0600); e != nil {
		return e
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	g, ctx := errgroup.WithContext(ctx)
	g.Go(func() error { return s.Run(ctx) })
	g.Go(func() error {
		defer context.AfterFunc(ctx, func() { l.Close() })()
		for {
			conn, e := l.Accept()
			if e != nil {
				if ctx.Err() != nil {
					return nil
				}
				return e
			}
			handle(conn, s)
		}
	})
	return g.Wait()
}

func handle(conn net.Conn, s *familyservice.Service) {
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	var q request
	if json.NewDecoder(io.LimitReader(conn, 1024)).Decode(&q) != nil {
		return
	}
	result, e := s.Review(q.Revision, q.Digest)
	if e == nil {
		_ = json.NewEncoder(conn).Encode(result)
	}
}

func review(socket string, q request) error {
	conn, e := net.DialTimeout("unix", socket, time.Second)
	if e != nil {
		return e
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(15 * time.Second))
	if e = json.NewEncoder(conn).Encode(q); e != nil {
		return e
	}
	var r familyservice.Review
	if e = json.NewDecoder(conn).Decode(&r); e != nil {
		return e
	}
	if q.Digest != "" {
		fmt.Println("Activated revision", r.Active.Revision)
		return nil
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(r)
}

func familyClient(c familyservice.Config) familyservice.Agent {
	const origin = "http://127.0.0.1:18443"
	if c.Thread == "" || c.T3URL != origin {
		return nil
	}
	if _, err := familyservice.Private(c.T3CredentialFile); err != nil {
		return nil
	}
	client, err := t3.New(origin, c.T3CredentialFile)
	if err != nil {
		return nil
	}
	return client
}
