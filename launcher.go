// Single-exe launcher: the PowerShell tool is embedded, unpacked next to the exe and started.
package main

import (
	"bufio"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
	"time"
)

//go:embed *.ps1 index.html rules.json error-guide.json 使い方.txt
var content embed.FS

var version = "dev"

// Files an administrator may extend: a changed copy is kept when a new version is unpacked.
var editable = map[string]bool{"rules.json": true, "error-guide.json": true}

const stateFile = "shipped.json"

func hash(b []byte) string { s := sha256.Sum256(b); return hex.EncodeToString(s[:]) }

// unpack writes the program files into dir and returns the editable files that were kept.
// Settings and history written by the tool are never touched.
func unpack(dir string, files map[string][]byte) ([]string, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	shipped := map[string]string{}
	if b, err := os.ReadFile(filepath.Join(dir, stateFile)); err == nil {
		_ = json.Unmarshal(b, &shipped)
	}
	var kept []string
	for name, data := range files {
		path := filepath.Join(dir, name)
		if old, err := os.ReadFile(path); err == nil && editable[name] && hash(old) != shipped[name] && hash(old) != hash(data) {
			// the new default is put next to it for comparison
			if err := os.WriteFile(path+".new", data, 0o644); err != nil {
				return nil, err
			}
			kept = append(kept, name)
			continue
		}
		if err := os.WriteFile(path, data, 0o644); err != nil {
			return nil, err
		}
		shipped[name] = hash(data)
	}
	b, err := json.MarshalIndent(shipped, "", "  ")
	if err != nil {
		return nil, err
	}
	return kept, os.WriteFile(filepath.Join(dir, stateFile), b, 0o644)
}

func quote(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

// command builds the PowerShell call. -Command is used so that several node names arrive as a list.
func command(script, nodes string, port int, askCredential, noBrowser bool) string {
	c := fmt.Sprintf("& %s -Port %d", quote(script), port)
	var list []string
	for _, n := range strings.Split(nodes, ",") {
		if n = strings.TrimSpace(n); n != "" {
			list = append(list, quote(n))
		}
	}
	if len(list) > 0 {
		c += " -Nodes " + strings.Join(list, ",")
	}
	if askCredential {
		c += " -AskCredential"
	}
	if noBrowser {
		c += " -NoBrowser"
	}
	return c
}

// running reports whether this tool already answers on the port.
func running(url string) bool {
	client := http.Client{Timeout: 3 * time.Second}
	res, err := client.Get(url + "api/status")
	if err != nil {
		return false
	}
	defer res.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	return res.StatusCode == http.StatusOK && strings.Contains(string(body), "\"connection\"")
}

func workDir() (string, error) {
	const name = "AzureLocalUpdateAssistant-files"
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	dir := filepath.Join(filepath.Dir(exe), name)
	if os.MkdirAll(dir, 0o755) == nil {
		if f, err := os.CreateTemp(dir, "write-*"); err == nil {
			f.Close()
			os.Remove(f.Name())
			return dir, nil
		}
	}
	base := os.Getenv("LOCALAPPDATA")
	if base == "" {
		return "", fmt.Errorf("cannot write next to the exe and LOCALAPPDATA is not set")
	}
	return filepath.Join(base, name), nil
}

func run() error {
	nodes := flag.String("nodes", "", "cluster or node names, comma separated (default: saved connection settings)")
	port := flag.Int("port", 44592, "local port")
	ask := flag.Bool("ask-credential", false, "ask for the user name and password used to connect to the nodes")
	noBrowser := flag.Bool("no-browser", false, "do not open the browser")
	showVersion := flag.Bool("version", false, "show the version")
	flag.Parse()
	if *showVersion {
		fmt.Println(version)
		return nil
	}

	url := fmt.Sprintf("http://127.0.0.1:%d/", *port)
	if running(url) {
		fmt.Println("すでに起動しています: " + url)
		if !*noBrowser {
			return exec.Command("rundll32", "url.dll,FileProtocolHandler", url).Start()
		}
		return nil
	}

	dir, err := workDir()
	if err != nil {
		return err
	}
	files := map[string][]byte{}
	entries, err := content.ReadDir(".")
	if err != nil {
		return err
	}
	for _, e := range entries {
		if files[e.Name()], err = content.ReadFile(e.Name()); err != nil {
			return err
		}
	}
	kept, err := unpack(dir, files)
	if err != nil {
		return fmt.Errorf("ファイルを展開できません (%s): %w", dir, err)
	}
	fmt.Printf("Azure Local Update Assistant %s\n作業フォルダー: %s\n", version, dir)
	fmt.Println("本ツールは Microsoft の正式なツールではありません。サポートも動作の保証もありません。自己責任でご利用ください。")
	for _, name := range kept {
		fmt.Printf("変更されているため %s はそのまま使います（新しい既定は %s.new）\n", name, name)
	}

	shell := filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	cmd := exec.Command(shell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command",
		command(filepath.Join(dir, "Start-AzureLocalUpdateAssistant.ps1"), *nodes, *port, *ask, *noBrowser))
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	// Ctrl+C reaches PowerShell too; wait for it to finish.
	signal.Ignore(os.Interrupt)
	started := time.Now()
	err = cmd.Run()
	// only a failure right at the start needs to stay on screen; a later end is the user stopping the tool
	if _, ended := err.(*exec.ExitError); ended && time.Since(started) > 20*time.Second {
		return nil
	}
	return err
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "起動できませんでした:", err)
		// keep the window of a double-clicked exe readable
		fmt.Fprintln(os.Stderr, "Enter キーで閉じます。")
		_, _ = bufio.NewReader(os.Stdin).ReadString('\n')
		os.Exit(1)
	}
}
