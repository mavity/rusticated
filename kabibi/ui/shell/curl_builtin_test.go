package shell

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"mvdan.cc/sh/v3/interp"
	"mvdan.cc/sh/v3/syntax"
)

func runCurlShellCommand(t *testing.T, ctx context.Context, dir, stdin, script string) (string, string, int) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	runner, err := createRunner(ctx, strings.NewReader(stdin), &stdout, &stderr, dir, nil)
	if err != nil {
		t.Fatalf("createRunner: %v", err)
	}
	prog, err := syntax.NewParser().Parse(strings.NewReader(script), "")
	if err != nil {
		t.Fatalf("parse %q: %v", script, err)
	}
	err = runner.Run(ctx, prog)
	exitCode := 0
	if err != nil {
		var status interp.ExitStatus
		if errors.As(err, &status) {
			exitCode = int(status)
		} else {
			t.Fatalf("runner.Run(%q) unexpected error: %v", script, err)
		}
	}
	return stdout.String(), stderr.String(), exitCode
}

func TestCurlBuiltinGetAndPipeline(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("expected GET, got %s", r.Method)
		}
		_, _ = io.WriteString(w, "hello world\n")
	}))
	defer srv.Close()

	dir := t.TempDir()
	out, errOut, code := runCurlShellCommand(t, context.Background(), dir, "", "curl -s "+srv.URL+" | tr a-z A-Z")
	if code != 0 {
		t.Fatalf("exit code = %d, stderr = %q", code, errOut)
	}
	if out != "HELLO WORLD\n" {
		t.Fatalf("stdout = %q, want %q", out, "HELLO WORLD\n")
	}
}

func TestCurlBuiltinPostHeadersAuthAndData(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			t.Errorf("method = %s, want POST", r.Method)
		}
		if got := r.Header.Get("Accept"); got != "application/json, text/plain" {
			t.Errorf("Accept = %q, want %q", got, "application/json, text/plain")
		}
		if got := r.Header.Get("User-Agent"); got != "custom-agent/2.0" {
			t.Errorf("User-Agent = %q, want %q", got, "custom-agent/2.0")
		}
		wantAuth := "Basic " + base64.StdEncoding.EncodeToString([]byte("alice:secret"))
		if got := r.Header.Get("Authorization"); got != wantAuth {
			t.Errorf("Authorization = %q, want %q", got, wantAuth)
		}
		body, _ := io.ReadAll(r.Body)
		_, _ = w.Write(body)
	}))
	defer srv.Close()

	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "payload.txt"), []byte("foo=bar\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	cmd := "curl -s -H 'Accept: application/json, text/plain' -A 'custom-agent/2.0' -u alice:secret -d @payload.txt -d 'baz=1' " + srv.URL
	out, errOut, code := runCurlShellCommand(t, context.Background(), dir, "", cmd)
	if code != 0 {
		t.Fatalf("exit code = %d, stderr = %q", code, errOut)
	}
	if out != "foo=bar&baz=1" {
		t.Fatalf("stdout = %q, want %q", out, "foo=bar&baz=1")
	}

	outStdin, errOut, code := runCurlShellCommand(t, context.Background(), dir, "from=stdin\n", "curl -s -H 'Accept: application/json, text/plain' -A 'custom-agent/2.0' -u alice:secret -d @- "+srv.URL)
	if code != 0 {
		t.Fatalf("stdin exit code = %d, stderr = %q", code, errOut)
	}
	if outStdin != "from=stdin" {
		t.Fatalf("stdin stdout = %q, want %q", outStdin, "from=stdin")
	}
}

func TestCurlBuiltinRedirectsAndHead(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/redir":
			http.Redirect(w, r, "/final", http.StatusFound)
		case "/final":
			w.Header().Set("X-Test", "ok")
			if r.Method != http.MethodHead {
				_, _ = io.WriteString(w, "arrived")
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	dir := t.TempDir()

	// Without -L, redirect is not followed.
	out, _, code := runCurlShellCommand(t, context.Background(), dir, "", "curl -s -i "+srv.URL+"/redir")
	if code != 0 {
		t.Fatalf("code = %d", code)
	}
	if !strings.Contains(out, "302 Found") {
		t.Fatalf("expected 302 Found without -L, got %q", out)
	}

	// With -L, redirect is followed.
	out, _, code = runCurlShellCommand(t, context.Background(), dir, "", "curl -s -L "+srv.URL+"/redir")
	if code != 0 {
		t.Fatalf("code = %d", code)
	}
	if out != "arrived" {
		t.Fatalf("stdout = %q, want %q", out, "arrived")
	}

	// -I performs HEAD and omits body.
	out, _, code = runCurlShellCommand(t, context.Background(), dir, "", "curl -s -I "+srv.URL+"/final")
	if code != 0 {
		t.Fatalf("code = %d", code)
	}
	if !strings.Contains(out, "X-Test: ok") || strings.Contains(out, "arrived") {
		t.Fatalf("unexpected -I output: %q", out)
	}
}

func TestCurlBuiltinFailAndOutputFiles(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/missing" {
			http.Error(w, "nope", http.StatusNotFound)
			return
		}
		_, _ = io.WriteString(w, "saved-content")
	}))
	defer srv.Close()

	dir := t.TempDir()

	// -fs suppresses error output and body, returns 22.
	out, errOut, code := runCurlShellCommand(t, context.Background(), dir, "", "curl -fs "+srv.URL+"/missing")
	if code != 22 || out != "" || errOut != "" {
		t.Fatalf("-fs got code=%d out=%q err=%q", code, out, errOut)
	}

	// -fsS shows error on stderr.
	out, errOut, code = runCurlShellCommand(t, context.Background(), dir, "", "curl -fsS "+srv.URL+"/missing")
	if code != 22 || out != "" || !strings.Contains(errOut, "404") {
		t.Fatalf("-fsS got code=%d out=%q err=%q", code, out, errOut)
	}

	// -o writes to file in hc.Dir.
	_, errOut, code = runCurlShellCommand(t, context.Background(), dir, "", "curl -s -o out.txt "+srv.URL+"/file.txt")
	if code != 0 {
		t.Fatalf("-o code = %d, err = %q", code, errOut)
	}
	got, err := os.ReadFile(filepath.Join(dir, "out.txt"))
	if err != nil || string(got) != "saved-content" {
		t.Fatalf("out.txt = %q, err = %v", string(got), err)
	}

	// -O writes to remote filename in hc.Dir.
	_, errOut, code = runCurlShellCommand(t, context.Background(), dir, "", "curl -s -O "+srv.URL+"/remote.bin")
	if code != 0 {
		t.Fatalf("-O code = %d, err = %q", code, errOut)
	}
	got, err = os.ReadFile(filepath.Join(dir, "remote.bin"))
	if err != nil || string(got) != "saved-content" {
		t.Fatalf("remote.bin = %q, err = %v", string(got), err)
	}
}

func TestCurlBuiltinTimeoutAndHelp(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-time.After(500 * time.Millisecond):
			_, _ = io.WriteString(w, "late")
		case <-r.Context().Done():
		}
	}))
	defer srv.Close()

	dir := t.TempDir()
	_, errOut, code := runCurlShellCommand(t, context.Background(), dir, "", "curl -sS -m 0.05 "+srv.URL)
	if code != 28 {
		t.Fatalf("timeout code = %d, want 28 (stderr=%q)", code, errOut)
	}

	out, _, code := runCurlShellCommand(t, context.Background(), dir, "", "curl --version")
	if code != 0 || !strings.Contains(out, "kabibi") {
		t.Fatalf("--version got code=%d out=%q", code, out)
	}

	out, _, code = runCurlShellCommand(t, context.Background(), dir, "", "curl --help")
	if code != 0 || !strings.Contains(out, "Usage: curl") {
		t.Fatalf("--help got code=%d out=%q", code, out)
	}
}

func TestCurlBuiltinExecutionSession(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "session-ok")
	}))
	defer srv.Close()

	dir := t.TempDir()
	es, err := NewExecutionSession(dir)
	if err != nil {
		t.Fatalf("NewExecutionSession: %v", err)
	}
	defer es.Close()

	for _, input := range []string{"curl", "curl " + srv.URL} {
		route, _ := es.ClassifyInput(input)
		if route != RouteShell {
			t.Fatalf("ClassifyInput(%q) = %v, want RouteShell", input, route)
		}
	}

	rec, err := es.RunCommand(context.Background(), "which curl", nil, SourceUserShell, nil)
	if err != nil || rec.ExitCode != 0 || strings.TrimSpace(rec.Output) != "curl" {
		t.Fatalf("which curl got rec=%+v err=%v", rec, err)
	}

	rec, err = es.RunCommand(context.Background(), "curl", nil, SourceUserShell, nil)
	if !errors.Is(err, interp.ExitStatus(2)) || rec.ExitCode != 2 || !strings.Contains(rec.Output, "curl: no URL specified") {
		t.Fatalf("bare curl got rec=%+v err=%v", rec, err)
	}

	rec, err = es.RunCommand(context.Background(), "curl -s "+srv.URL, nil, SourceUserShell, nil)
	if err != nil || rec.ExitCode != 0 || rec.Output != "session-ok" {
		t.Fatalf("curl -s got rec=%+v err=%v", rec, err)
	}
}
