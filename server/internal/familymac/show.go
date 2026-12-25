// Package familymac sends one cancellable reminder to a fixed Mac.
package familymac

import (
	"context"
	"encoding/base64"
	"errors"
	"io"
	"os/exec"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// Show returns true only for an explicit snooze. Cancel ctx on arrival.
func Show(ctx context.Context, warning string) (bool, error) {
	ctx, cancel := context.WithTimeout(ctx, 22*time.Second)
	defer cancel()
	// An unrestricted account would run false. Only the forced command can display.
	cmd := exec.CommandContext(ctx, "/usr/bin/ssh", "-F", "/srv/automation-server/family-mac/ssh_config",
		"-T", "-oBatchMode=yes", "-oIdentitiesOnly=yes", "-oIdentityAgent=none",
		"-oStrictHostKeyChecking=yes", "-oClearAllForwardings=yes", "-oConnectTimeout=5",
		"family-mac", "/usr/bin/false")
	return show(ctx, warning, cmd)
}

func show(ctx context.Context, warning string, cmd *exec.Cmd) (bool, error) {
	if len(warning) > 1024 || !utf8.ValidString(warning) || strings.TrimSpace(warning) == "" || strings.ContainsFunc(warning, func(r rune) bool {
		return r != '\n' && (unicode.IsControl(r) || unicode.Is(unicode.Cf, r))
	}) {
		return false, errors.New("invalid Mac reminder text")
	}
	// Leave stdin open until exit. EOF tells the Mac to close the dialog.
	in, err := cmd.StdinPipe()
	if err != nil {
		return false, err
	}
	defer in.Close()
	if err := cmd.Start(); err != nil {
		return false, err
	}
	_, writeErr := io.WriteString(in, base64.RawURLEncoding.EncodeToString([]byte(warning))+"\n")
	if writeErr != nil {
		_ = cmd.Process.Kill()
	}
	err = cmd.Wait()
	if ctx.Err() != nil {
		return false, ctx.Err()
	}
	if writeErr != nil {
		return false, writeErr
	}
	if exit, ok := err.(*exec.ExitError); ok && exit.ExitCode() == 10 {
		return true, nil
	}
	return false, err
}
