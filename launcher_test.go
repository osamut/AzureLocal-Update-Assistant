package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestUnpackKeepsUserChanges(t *testing.T) {
	dir := t.TempDir()
	read := func(name string) string { b, _ := os.ReadFile(filepath.Join(dir, name)); return string(b) }
	v1 := map[string][]byte{"index.html": []byte("page1"), "rules.json": []byte("rules1"), "error-guide.json": []byte("guide1")}
	if _, err := unpack(dir, v1); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(dir, "error-guide.json"), []byte("mine"), 0o644)
	os.WriteFile(filepath.Join(dir, "connection.json"), []byte("settings"), 0o644)
	v2 := map[string][]byte{"index.html": []byte("page2"), "rules.json": []byte("rules2"), "error-guide.json": []byte("guide2")}
	kept, err := unpack(dir, v2)
	if err != nil {
		t.Fatal(err)
	}
	if len(kept) != 1 || read("error-guide.json") != "mine" || read("error-guide.json.new") != "guide2" {
		t.Fatalf("user change not kept: %v %q", kept, read("error-guide.json"))
	}
	if read("index.html") != "page2" || read("rules.json") != "rules2" || read("connection.json") != "settings" {
		t.Fatal("program files not updated or settings touched")
	}
}

func TestCommand(t *testing.T) {
	c := command(`C:\a b\o'k\Start-AzureLocalUpdateAssistant.ps1`, " n1, n2 ", 5000, true, false)
	if c != `& 'C:\a b\o''k\Start-AzureLocalUpdateAssistant.ps1' -Port 5000 -Nodes 'n1','n2' -AskCredential` {
		t.Fatal(c)
	}
	if c := command("s.ps1", "", 1, false, true); !strings.HasSuffix(c, "-Port 1 -NoBrowser") || strings.Contains(c, "-Nodes") {
		t.Fatal(c)
	}
}

func TestEmbeddedFiles(t *testing.T) {
	for _, name := range []string{"Start-AzureLocalUpdateAssistant.ps1", "AzureLocalCollectorServer.ps1", "AzureLocalDataUpdate.ps1", "AzureLocalMoreProbes.ps1", "index.html", "rules.json", "error-guide.json", "使い方.txt"} {
		if _, err := content.ReadFile(name); err != nil {
			t.Error(name, err)
		}
	}
}
