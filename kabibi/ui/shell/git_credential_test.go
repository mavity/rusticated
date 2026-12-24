package shell

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"ai"
	"github.com/mavity/rusticated/kabibi/credstore"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"mvdan.cc/sh/v3/interp"
)

func TestGitCredentialApproveFillRejectIsolatedFromCopilot(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)

	ctx := t.Context()
	// Seed a separate github-copilot token; Git credential fill must NOT reuse it.
	if _, err := credstore.Modify(ctx, "github-copilot", func(_ *credstore.Credential) (*credstore.Credential, error) {
		return &credstore.Credential{
			Type:   credstore.CredentialOAuth,
			Access: "copilot-only-token",
		}, nil
	}); err != nil {
		t.Fatalf("seed github-copilot credstore: %v", err)
	}

	// Non-interactive fill with no Git credential must fail fast (not use Copilot token).
	stdout, stderr, err := runGitCommandForTest(t, home, "protocol=https\nhost=github.com\n\n", "credential", "fill")
	if err == nil {
		t.Fatalf("expected fill without git credential to fail, got stdout=%q", stdout)
	}
	if strings.Contains(stdout, "copilot-only-token") {
		t.Fatal("git credential fill leaked github-copilot token")
	}
	if !strings.Contains(stderr, "authentication required for github.com") {
		t.Fatalf("unexpected stderr: %q", stderr)
	}

	// Approve stores under git:github.com.
	_, stderr, err = runGitCommandForTest(t, home, "protocol=https\nhost=github.com\nusername=octocat\npassword=git-pat-123\n\n", "credential", "approve")
	if err != nil {
		t.Fatalf("git credential approve failed: %v (stderr=%q)", err, stderr)
	}

	// Fill returns the approved Git credential.
	stdout, stderr, err = runGitCommandForTest(t, home, "protocol=https\nhost=github.com\n\n", "credential", "fill")
	if err != nil {
		t.Fatalf("git credential fill failed: %v (stderr=%q)", err, stderr)
	}
	if !strings.Contains(stdout, "username=octocat\n") || !strings.Contains(stdout, "password=git-pat-123\n") {
		t.Fatalf("unexpected fill stdout: %q", stdout)
	}

	// Reject removes git:github.com without touching github-copilot.
	if _, stderr, err = runGitCommandForTest(t, home, "protocol=https\nhost=github.com\n\n", "credential", "reject"); err != nil {
		t.Fatalf("git credential reject failed: %v (stderr=%q)", err, stderr)
	}
	if cred, err := credstore.Read(ctx, gitcore.NormalizeGitCredentialProviderID("github.com")); err != nil || cred != nil {
		t.Fatalf("expected git:github.com removed, got cred=%+v err=%v", cred, err)
	}
	if cred, err := credstore.Read(ctx, "github-copilot"); err != nil || cred == nil || cred.Access != "copilot-only-token" {
		t.Fatalf("expected github-copilot preserved, got cred=%+v err=%v", cred, err)
	}
}

func TestParseGitCredentialInputURL(t *testing.T) {
	req, err := parseGitCredentialInput(strings.NewReader("url=https://alice:secret@example.com/org/repo.git\n\n"))
	if err != nil {
		t.Fatalf("parseGitCredentialInput: %v", err)
	}
	if req.protocol != "https" || req.host != "example.com" || req.path != "org/repo.git" || req.username != "alice" || req.password != "secret" {
		t.Fatalf("unexpected parsed request: %+v", req)
	}
}

func TestOAuthConfigLookup(t *testing.T) {
	cfg := []string{
		"credential.oauthClientId=global-id",
		"credential.https://github.com.oauthClientId=host-id",
		"credential.https://github.com.oauthScopes=repo read:org",
	}
	if got := oauthClientIDFromConfig(cfg, "github.com"); got != "host-id" {
		t.Fatalf("host client id = %q, want host-id", got)
	}
	if got := oauthClientIDFromConfig(cfg, "ghe.example.com"); got != "global-id" {
		t.Fatalf("global client id = %q, want global-id", got)
	}
	if got := oauthScopesFromConfig(cfg, "github.com"); got != "repo read:org" {
		t.Fatalf("host scopes = %q, want %q", got, "repo read:org")
	}
}

func runGitCommandForTest(t *testing.T, dir, stdin string, args ...string) (string, string, error) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	es, err := NewExecutionSession(dir)
	if err != nil {
		t.Fatalf("create execution session: %v", err)
	}
	ctx := withExecSession(t.Context(), es, SourceUserShell)
	hc := interp.HandlerContext{
		Dir:    dir,
		Stdin:  strings.NewReader(stdin),
		Stdout: &stdout,
		Stderr: &stderr,
	}
	inv := gitInvocation{
		args:         args,
		effectiveDir: dir,
	}
	err = runGitCredential(withShellInvocationState(ctx, hc), hc, inv)
	return stdout.String(), stderr.String(), err
}

func TestRunGitHubDeviceFlowPendingThenComplete(t *testing.T) {
	polls := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/login/device/code":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"device_code":      "dev-123",
				"user_code":        "ABCD-EFGH",
				"verification_uri": "https://github.com/login/device",
				"expires_in":       30,
				"interval":         1,
			})
		case "/login/oauth/access_token":
			polls++
			if polls == 1 {
				_ = json.NewEncoder(w).Encode(map[string]any{"error": "authorization_pending"})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"access_token": "gho_test_token"})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)

	pr, pw := io.Pipe()
	t.Cleanup(func() {
		_ = pw.Close()
		_ = pr.Close()
	})
	var out bytes.Buffer
	term := &ai.StdioTerminalSession{
		Reader: pr,
		Writer: &out,
		TTY:    false,
	}
	tok, err := runGitHubDeviceFlow(t.Context(), term, server.URL, "client-abc", "repo", server.Client())
	if err != nil {
		t.Fatalf("runGitHubDeviceFlow: %v", err)
	}
	if tok != "gho_test_token" || polls != 2 {
		t.Fatalf("tok=%q polls=%d, want gho_test_token / 2", tok, polls)
	}
	if !strings.Contains(out.String(), "ABCD-EFGH") {
		t.Fatalf("expected user code in output, got %q", out.String())
	}
}

func TestRunGitHubLoopbackOAuthFlow(t *testing.T) {
	var gotClientID, gotClientSecret, gotCode, gotVerifier string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/login/oauth/access_token" {
			http.NotFound(w, r)
			return
		}
		if err := r.ParseForm(); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		gotClientID = r.FormValue("client_id")
		gotClientSecret = r.FormValue("client_secret")
		gotCode = r.FormValue("code")
		gotVerifier = r.FormValue("code_verifier")
		_ = json.NewEncoder(w).Encode(map[string]any{"access_token": "ghu_loopback_token"})
	}))
	t.Cleanup(server.Close)

	pr, pw := io.Pipe()
	t.Cleanup(func() {
		_ = pw.Close()
		_ = pr.Close()
	})
	var out bytes.Buffer
	term := &ai.StdioTerminalSession{
		Reader: pr,
		Writer: &out,
		TTY:    false,
	}
	tok, err := runGitHubLoopbackOAuthFlow(
		t.Context(),
		term,
		server.URL,
		"client-id-1",
		"client-secret-1",
		"repo",
		server.Client(),
		func(authURL, redirectURI string) {
			parsed, parseErr := url.Parse(authURL)
			if parseErr != nil {
				t.Errorf("parse authURL: %v", parseErr)
				return
			}
			if gotScope := parsed.Query().Get("scope"); gotScope != "repo" {
				t.Errorf("authURL scope = %q, want %q", gotScope, "repo")
			}
			state := parsed.Query().Get("state")
			go func() {
				resp, getErr := http.Get(redirectURI + "?code=code-xyz&state=" + url.QueryEscape(state))
				if getErr == nil {
					_ = resp.Body.Close()
				}
			}()
		},
	)
	if err != nil {
		t.Fatalf("runGitHubLoopbackOAuthFlow: %v", err)
	}
	if tok != "ghu_loopback_token" {
		t.Fatalf("tok = %q, want ghu_loopback_token", tok)
	}
	if gotClientID != "client-id-1" || gotClientSecret != "client-secret-1" || gotCode != "code-xyz" || gotVerifier == "" {
		t.Fatalf("unexpected exchange params: id=%q secret=%q code=%q verifier=%q", gotClientID, gotClientSecret, gotCode, gotVerifier)
	}
}
