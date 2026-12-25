package main

import (
	"os/exec"
	"strings"
	"testing"
)

func TestEmbeddedScripts(t *testing.T) {
	// Exercise shell quoting and stdin locally without running either entry point.
	for _, script := range []string{source, destination} {
		cmd := exec.Command("sh", "-c", pythonCommand("__name__ = 'fixture'\n"+script+"\nassert sys.stdin.read() == 'fixture'"))
		cmd.Stdin = strings.NewReader("fixture")
		if err := cmd.Run(); err != nil {
			t.Fatal(err)
		}
	}
}
