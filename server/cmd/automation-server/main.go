// Command automation-server bridges a private Telegram chat to local T3.
package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/andreyvit/automation/server/internal/bot"
	"github.com/andreyvit/automation/server/internal/hooks"
	"github.com/andreyvit/automation/server/internal/mobile"
	"github.com/andreyvit/automation/server/internal/t3"
	"github.com/andreyvit/automation/server/internal/telegram"
	bolt "go.etcd.io/bbolt"
)

type config struct {
	MobileRoutes                          map[string]string // Additional private destinations, never Telegram commands.
	Mobile                                *mobile.Bundle
	Bot                                   bot.Config
	TelegramToken, ScribeKey, StatusToken string
	Hooks                                 map[string]hooks.Route
}

const origin = "http://127.0.0.1:3773"

func load(path string) (config, error) {
	var c config
	f, err := os.Open(path)
	if err != nil {
		return c, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() || st.Mode().Perm()&0077 != 0 {
		return c, errors.New("private config file required (0600)")
	}
	d := json.NewDecoder(f)
	d.DisallowUnknownFields()
	if d.Decode(&c) != nil || d.Decode(new(any)) != io.EOF || len(c.StatusToken) < 32 || c.TelegramToken == "" || c.ScribeKey == "" {
		return c, errors.New("invalid configuration or missing credentials")
	}
	return c, nil
}

func main() {
	configPath := flag.String("config", "/etc/automation-server/config.json", "private config file")
	data := flag.String("data", "/srv/automation-server/data", "private state directory")
	pair := flag.Bool("pair", false, "read a pairing token from stdin and exit")
	pairRoute := flag.String("pair-route", "", "with -pair, select a remote route")
	check := flag.Bool("check", false, "verify configuration and T3 session without polling Telegram")
	rebind := flag.Bool("rebind", false, "apply changed routes to drained state and exit")
	mint := flag.Bool("enroll-code", false, "mint one code from the running service via its private socket")
	mcpMode := flag.Bool("mobile-mcp", false, "run the trusted Mobile controls MCP on stdio")
	flag.Parse()
	if *mcpMode {
		if *pair || *check || *rebind || *mint || *pairRoute != "" {
			log.Fatal("select only one action")
		}
		if err := mobile.RunMCP(context.Background(), filepath.Join(*data, "control.sock")); err != nil {
			log.Fatal(err)
		}
		return
	}
	if *pairRoute != "" && !*pair {
		log.Fatal("-pair-route requires -pair")
	}
	if *mint {
		if *pair || *check || *rebind {
			log.Fatal("select only one action")
		}
		if err := printCode(*data); err != nil {
			log.Fatal(err)
		}
		return
	}
	if (*rebind && (*pair || *check)) || (*check && *pair) {
		log.Fatal("select only one action")
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, *configPath, *data, *pair, *check, *rebind, *pairRoute); err != nil && !errors.Is(err, context.Canceled) {
		log.Fatal(err)
	}
}
func run(ctx context.Context, path, data string, pair, check, rebind bool, pairRoute string) error {
	c, err := load(path)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(data, 0700); err != nil {
		return err
	}
	st, err := os.Stat(data)
	if err != nil || st.Mode().Perm()&0077 != 0 {
		return errors.New("private state directory required (0700)")
	}
	db, err := bolt.Open(filepath.Join(data, "state.db"), 0600, &bolt.Options{Timeout: time.Second})
	if err != nil {
		return err
	}
	defer db.Close()

	client, err := t3.New(origin, filepath.Join(data, "session.json"))
	if err != nil {
		return errors.New("cannot initialize T3 client")
	}
	routes, err := c.destinations()
	if err != nil {
		return err
	}
	targets, err := resolve(routes, client, data)
	if err != nil {
		return err
	}
	if rebind {
		return c.Bot.Rebind(db)
	}
	var phone *mobile.API
	if c.Mobile != nil {
		phone, err = mobile.New(db, *c.Mobile, routes, targets)
		if err == nil {
			err = phone.ConfigurePush(filepath.Dir(path))
		}
		if err != nil {
			return err
		}
	}
	tg := telegram.New(c.TelegramToken, c.ScribeKey)
	service, err := bot.New(c.Bot, db, tg, targets)
	if err != nil {
		return err
	}
	handler, err := hooks.New(origin, c.Hooks, db)
	if err != nil {
		return errors.New("invalid hook configuration")
	}
	if pair {
		line, err := bufio.NewReader(os.Stdin).ReadString('\n')
		if (err != nil && err != io.EOF) || strings.TrimSpace(line) == "" {
			return errors.New("expected pairing token on stdin")
		}
		deadline, cancel := context.WithTimeout(ctx, 30*time.Second)
		defer cancel()
		pairClient := client
		if pairRoute != "" {
			dest, ok := targets[routes[pairRoute]]
			if !ok || dest.client == client {
				return errors.New("expected remote route")
			}
			pairClient = dest.client.(*t3.Client)
		}
		if pairClient.Pair(deadline, strings.TrimSpace(line)) != nil {
			return errors.New("T3 pairing failed")
		}
		return nil
	}
	err = startupCheck(ctx, client.Check, check)
	if err != nil {
		if !check && ctx.Err() == nil {
			// Suppress repeated alerts on systemd restart until a successful handshake.
			if firstFailure(db) {
				_ = service.Notify(ctx, "", "T3 connection failed. Check pairing and version.")
			}
		}
		return errors.New("T3 handshake failed")
	}
	if check {
		for _, dest := range targets {
			deadline, stop := context.WithTimeout(ctx, 30*time.Second)
			err := dest.client.(*t3.Client).CheckThread(deadline, dest.thread)
			stop()
			if err != nil {
				return fmt.Errorf("route read failed: %w", err)
			}
		}
		fmt.Println("Configuration, T3 handshake and route reads OK")
		return nil
	}
	if err := db.Update(func(tx *bolt.Tx) error {
		if b := tx.Bucket([]byte("health")); b != nil {
			return b.Delete([]byte("alert"))
		}
		return nil
	}); err != nil {
		return err
	}
	return serve(ctx, service, handler, c.StatusToken, phone, data)
}

func firstFailure(db *bolt.DB) bool {
	first := false
	err := db.Update(func(tx *bolt.Tx) error {
		b, err := tx.CreateBucketIfNotExists([]byte("health"))
		if err != nil {
			return err
		}
		if b.Get([]byte("alert")) != nil {
			return nil
		}
		first = true
		return b.Put([]byte("alert"), []byte("1"))
	})
	return err == nil && first
}

func routes(service *bot.Service, h http.Handler, token string) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/hooks/", h)
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+token)) != 1 {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(service.Status())
	})
	return mux
}

func serve(parent context.Context, service *bot.Service, h http.Handler, token string, phone *mobile.API, data string) error {
	l, err := net.Listen("tcp", "127.0.0.1:3884")
	if err != nil {
		return err
	}
	defer l.Close()
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	srv := &http.Server{Handler: routes(service, h, token), ReadTimeout: 10 * time.Second, WriteTimeout: 20 * time.Second, IdleTimeout: time.Minute, BaseContext: func(net.Listener) context.Context { return ctx }}
	result := make(chan error, 6)
	var wg sync.WaitGroup
	if phone != nil {
		listener, err := net.Listen("tcp", "127.0.0.1:3885")
		if err != nil {
			return err
		}
		defer listener.Close()
		path := filepath.Join(data, "mint.sock")
		// We hold the exclusive database lock in this private directory.
		if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			return err
		}
		local, err := net.Listen("unix", path)
		if err != nil {
			return err
		}
		defer local.Close()
		controlPath := filepath.Join(data, "control.sock")
		if err := os.Remove(controlPath); err != nil && !os.IsNotExist(err) {
			return err
		}
		control, err := net.Listen("unix", controlPath)
		if err != nil {
			return err
		}
		defer control.Close()
		wg.Go(func() { result <- phone.ServeControl(control) })
		if err := phone.Diagnostics(data); err != nil {
			return err
		}
		photoPath := filepath.Join(data, "photos.sock")
		if err := os.Remove(photoPath); err != nil && !os.IsNotExist(err) {
			return err
		}
		photos, err := net.Listen("unix", photoPath)
		if err != nil {
			return err
		}
		defer photos.Close()
		context.AfterFunc(ctx, func() { photos.Close() })
		wg.Go(func() { result <- phone.ServePhotos(photos) })
		wg.Go(func() { phone.ServeWake(ctx) })
		wg.Go(func() { phone.ServePageEvents(ctx) })
		mobileServer := &http.Server{Handler: phone.Handler(), ReadTimeout: 10 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: time.Minute}
		defer mobileServer.Close()
		wg.Go(func() { result <- mobileServer.Serve(listener) })
		wg.Go(func() { result <- mintLoop(local, phone) })
		context.AfterFunc(ctx, func() { control.Close(); local.Close(); mobileServer.Close() })
	}
	wg.Go(func() { result <- srv.Serve(l) })
	wg.Go(func() { result <- service.Run(ctx) })
	err = <-result
	cancel()
	shutdown, finish := context.WithTimeout(context.Background(), 15*time.Second)
	defer finish()
	if srv.Shutdown(shutdown) != nil {
		_ = srv.Close()
	}
	wg.Wait()
	return err
}

// Systemd orders process starts, not socket readiness. Explicit checks stay fast.
func startupCheck(ctx context.Context, check func(context.Context) error, once bool) error {
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	for delay := time.Second; ; delay = min(delay*2, 10*time.Second) {
		attempt, finish := context.WithTimeout(ctx, 20*time.Second)
		err := check(attempt)
		finish()
		if once || (!errors.Is(err, t3.ErrTransport) && !errors.Is(err, context.DeadlineExceeded)) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(delay):
		}
	}
}

func mintLoop(l net.Listener, a *mobile.API) error {
	for {
		c, err := l.Accept()
		if err != nil {
			return err
		}
		_ = c.SetWriteDeadline(time.Now().Add(time.Second))
		_, _ = fmt.Fprintln(c, a.Mint())
		c.Close()
	}
}
func printCode(data string) error {
	c, err := net.DialTimeout("unix", filepath.Join(data, "mint.sock"), 3*time.Second)
	if err != nil {
		return err
	}
	defer c.Close()
	_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
	code, err := bufio.NewReader(c).ReadString('\n')
	if err != nil {
		return err
	}
	_, err = fmt.Print(code)
	return err
}
