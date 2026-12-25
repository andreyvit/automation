package main

import (
	"encoding/json"
	"net"
	"os"
	"testing"

	"github.com/andreyvit/automation/server/internal/familynight"
	"github.com/andreyvit/automation/server/internal/familyservice"
)

func TestPrivateControl(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	c := familyservice.Config{MemberID: 1, OwnerID: 2, MemberName: "Example", StateFile: dir + "/state", RulesFile: dir + "/rules", SpecFile: dir + "/spec"}
	rules, _ := json.Marshal(familynight.DefaultRules())
	if err := os.WriteFile(c.RulesFile, rules, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(c.SpecFile, []byte("initial"), 0600); err != nil {
		t.Fatal(err)
	}
	s, err := familyservice.Open(c, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	for _, q := range []request{{}, {Revision: 1, Digest: "missing"}} {
		client, server := net.Pipe()
		go handle(server, s)
		if err := json.NewEncoder(client).Encode(q); err != nil {
			t.Fatal(err)
		}
		var r familyservice.Review
		err = json.NewDecoder(client).Decode(&r)
		client.Close()
		if q.Digest != "" {
			if err == nil {
				t.Fatal("accepted nonexistent proposal")
			}
		} else if err != nil || r.Active.Spec != "initial" || r.Active.MemberName != "Example" || r.ChatEnabled {
			t.Fatal(r, err)
		}
	}
}

func TestPinOrigin(t *testing.T) {
	file := t.TempDir() + "/session"
	if err := os.WriteFile(file, []byte("synthetic"), 0600); err != nil {
		t.Fatal(err)
	}
	c := familyservice.Config{Thread: "thread", T3CredentialFile: file, T3URL: "http://127.0.0.1:18443"}
	if familyClient(c) == nil {
		t.Fatal("pinned origin rejected")
	}
	c.T3URL = "http://127.0.0.1:18444"
	if familyClient(c) != nil {
		t.Fatal("other origin accepted")
	}
	c.T3URL = "http://127.0.0.1:18443"
	c.T3CredentialFile = file + ".missing"
	if familyClient(c) != nil {
		t.Fatal("missing session accepted")
	}
}
