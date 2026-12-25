// Command family-t3-pair creates one independent session as the family-server user.
package main

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/andreyvit/automation/server/internal/t3"
)

func main() {
	if !pair() {
		println("Family pairing or check failed. Check the private directory, new filename and server.")
		os.Exit(1)
	}
}

func pair() bool {
	if os.Geteuid() == 0 || len(os.Args) != 2 || !filepath.IsAbs(os.Args[1]) {
		return false
	}
	path := os.Args[1]
	dir, err := os.Lstat(filepath.Dir(path))
	if err != nil || !dir.IsDir() || dir.Mode().Perm()&0077 != 0 {
		return false
	}
	if _, err := os.Lstat(path); !os.IsNotExist(err) {
		return false
	}
	token, err := io.ReadAll(io.LimitReader(os.Stdin, 4097))
	if err != nil || len(token) == 0 || len(token) > 4096 {
		return false
	}
	c, err := t3.New("http://127.0.0.1:18443", path)
	if err != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	return c.Pair(ctx, string(token)) == nil && c.Check(ctx) == nil
}
