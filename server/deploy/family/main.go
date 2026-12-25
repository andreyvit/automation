// One-time operator tool. Neither SSH command contains private values.
package main

import (
	"bytes"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strings"

	"github.com/andreyvit/automation/server/internal/familynight"
)

//go:embed export.py
var source string

//go:embed install.py
var destination string

func pythonCommand(script string) string {
	return "python3 -I -c '" + strings.ReplaceAll(script, "'", "'\\''") + "'"
}

func main() {
	if len(os.Args) != 2 || os.Args[1] != "--supervised-cutover" {
		fmt.Fprintln(os.Stderr, "Requires --supervised-cutover. Read README first.")
		os.Exit(2)
	}
	const key = "FAMILY_LEGACY_MEMBER_KEY"
	member := os.Getenv(key)
	if err := os.Unsetenv(key); err != nil || !regexp.MustCompile("^[a-z]{1,32}$").MatchString(member) {
		fmt.Fprintln(os.Stderr, "Set FAMILY_LEGACY_MEMBER_KEY privately to the legacy lowercase member key.")
		os.Exit(2)
	}
	var rules familynight.Rules
	decoder := json.NewDecoder(os.Stdin)
	decoder.DisallowUnknownFields()
	if decoder.Decode(&rules) != nil || decoder.Decode(new(any)) != io.EOF || !rules.Enabled || rules.Validate() != nil {
		fmt.Fprintln(os.Stderr, "Provide one reviewed, enabled rules JSON object on stdin.")
		os.Exit(2)
	}
	read := exec.Command("ssh", "-T", "-oBatchMode=yes", "family-source", pythonCommand(source))
	read.Stdin = strings.NewReader(member)
	data, err := read.Output()
	if err != nil || !json.Valid(data) {
		fmt.Fprintln(os.Stderr, "Source check failed. Verify stopped daemon, config, state and pending work.")
		os.Exit(1)
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	if enc.Encode(json.RawMessage(data)) != nil || enc.Encode(rules) != nil {
		os.Exit(1)
	}
	write := exec.Command("ssh", "-T", "-oBatchMode=yes", "family-destination", "sudo -n "+pythonCommand(destination))
	write.Stdin = &buf
	if write.Run() != nil {
		fmt.Fprintln(os.Stderr, "Destination refused or incomplete. Check service, identity and private directories before retrying.")
		os.Exit(1)
	}
	fmt.Println("Installed first-run files only. Service remains stopped.")
}
