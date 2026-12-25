package familymac

import (
	"context"
	"encoding/base64"
	"errors"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestShow(t *testing.T) {
	const warning = "Hi 🌙\n' ; $(false) --lock"
	for _, code := range []string{"0", "10", "255"} {
		cmd := exec.CommandContext(t.Context(), "/bin/sh", "-c", `read -r payload && [ "$payload" = "$1" ] || exit 3; exit "$2"`, "fake", base64.RawURLEncoding.EncodeToString([]byte(warning)), code)
		snooze, err := show(t.Context(), warning, cmd)
		if snooze != (code == "10") || (err != nil) != (code == "255") {
			t.Fatalf("%s: %v %v", code, snooze, err)
		}
	}
	for _, s := range []string{" ", "\xff", "a\x00", "a\r", "\u202ehi", strings.Repeat("a", 1025)} {
		if _, err := show(t.Context(), s, nil); err == nil {
			t.Fatal("accepted invalid warning")
		}
	}
}

func TestCancel(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/bin/sh", "-c", "read -r line; read -r eof")
	if snooze, err := show(ctx, "test", cmd); snooze || !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("%v %v", snooze, err)
	}
}
