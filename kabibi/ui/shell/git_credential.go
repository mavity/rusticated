package shell

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"

	"ai"
	"github.com/mavity/rusticated/kabibi/credstore"
	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/platform"
	"mvdan.cc/sh/v3/interp"
)

type gitCredentialRequest struct {
	protocol string
	host     string
	path     string
	username string
	password string
}

func (r gitCredentialRequest) targetURL() *url.URL {
	scheme := r.protocol
	if scheme == "" {
		scheme = "https"
	}
	u := &url.URL{
		Scheme: scheme,
		Host:   r.host,
	}
	if r.path != "" {
		if strings.HasPrefix(r.path, "/") {
			u.Path = r.path
		} else {
			u.Path = "/" + r.path
		}
	}
	if r.username != "" {
		if r.password != "" {
			u.User = url.UserPassword(r.username, r.password)
		} else {
			u.User = url.User(r.username)
		}
	}
	return u
}

func runGitCredential(ctx context.Context, hc interp.HandlerContext, invocation gitInvocation) error {
	if len(invocation.args) < 2 {
		fmt.Fprintln(hc.Stderr, "usage: git credential <fill|approve|reject>")
		return interp.ExitStatus(2)
	}
	action := invocation.args[1]
	if action != "fill" && action != "approve" && action != "reject" {
		fmt.Fprintf(hc.Stderr, "git credential: unknown action %q (expected fill, approve, or reject)\n", action)
		return interp.ExitStatus(2)
	}

	req, err := parseGitCredentialInput(hc.Stdin)
	if err != nil {
		fmt.Fprintf(hc.Stderr, "git credential %s: %v\n", action, err)
		return interp.ExitStatus(1)
	}
	target := req.targetURL()
	host := strings.ToLower(strings.TrimSpace(target.Hostname()))
	if host == "" {
		fmt.Fprintf(hc.Stderr, "git credential %s: missing host\n", action)
		return interp.ExitStatus(128)
	}
	providerID := gitcore.NormalizeGitCredentialProviderID(host)

	switch action {
	case "reject":
		if err := credstore.Remove(ctx, providerID); err != nil {
			fmt.Fprintf(hc.Stderr, "git credential reject: %v\n", err)
			return interp.ExitStatus(1)
		}
		return nil

	case "approve":
		password := req.password
		if password == "" {
			fmt.Fprintln(hc.Stderr, "git credential approve: missing password/token")
			return interp.ExitStatus(128)
		}
		username := req.username
		if username == "" {
			username = "x-access-token"
		}
		if err := saveGitCredstore(ctx, providerID, username, password); err != nil {
			fmt.Fprintf(hc.Stderr, "git credential approve: %v\n", err)
			return interp.ExitStatus(1)
		}
		if credstore.IsVolatile() {
			fmt.Fprintln(hc.Stderr, "warning: persistent browser storage unavailable; credential kept in memory for this session only")
		}
		return nil

	case "fill":
		fsys, _, err := newHostFS(invocation.effectiveDir)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git credential fill: %v\n", err)
			return interp.ExitStatus(1)
		}
		execSess, _ := execSessionFromContext(ctx)
		env, err := buildGitEnv(execSess, hc, fsys, invocation.config)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git credential fill: %v\n", err)
			return interp.ExitStatus(1)
		}
		authEnv := make(map[string]string, len(env))
		for k, v := range env {
			authEnv[k] = v
		}
		if env["HOME"] != "" {
			authEnv["HOME"] = fsys.toOSPath(env["HOME"])
		}

		cred, found, err := resolveGitHTTPCredential(ctx, authEnv, target)
		if err != nil {
			fmt.Fprintf(hc.Stderr, "git credential fill: %v\n", err)
			return interp.ExitStatus(1)
		}
		if !found {
			if !isInteractiveGitAuth(ctx, execSess, hc) {
				fmt.Fprintln(hc.Stderr, nonInteractiveGitAuthMessage(host))
				return interp.ExitStatus(128)
			}
			cred, found, err = promptGitCredential(ctx, hc, target, invocation.effectiveDir, invocation.config, false)
			if err != nil {
				fmt.Fprintf(hc.Stderr, "git credential fill: %v\n", err)
				return interp.ExitStatus(128)
			}
			if !found {
				fmt.Fprintln(hc.Stderr, nonInteractiveGitAuthMessage(host))
				return interp.ExitStatus(128)
			}
		}

		if req.protocol != "" {
			fmt.Fprintf(hc.Stdout, "protocol=%s\n", req.protocol)
		}
		fmt.Fprintf(hc.Stdout, "host=%s\n", req.host)
		if req.path != "" {
			fmt.Fprintf(hc.Stdout, "path=%s\n", req.path)
		}
		fmt.Fprintf(hc.Stdout, "username=%s\n", cred.Username)
		fmt.Fprintf(hc.Stdout, "password=%s\n\n", cred.Password)
		return nil
	}
	return nil
}

func parseGitCredentialInput(r io.Reader) (gitCredentialRequest, error) {
	var req gitCredentialRequest
	if r == nil {
		return req, nil
	}
	scanner := bufio.NewScanner(r)
	for scanner.Scan() {
		line := strings.TrimRight(scanner.Text(), "\r\n")
		if line == "" {
			break
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		switch key {
		case "protocol":
			req.protocol = strings.TrimSpace(value)
		case "host":
			req.host = strings.TrimSpace(value)
		case "path":
			req.path = strings.TrimSpace(value)
		case "username":
			req.username = value
		case "password":
			req.password = value
		case "url":
			if parsed, err := url.Parse(strings.TrimSpace(value)); err == nil {
				if parsed.Scheme != "" {
					req.protocol = parsed.Scheme
				}
				if parsed.Host != "" {
					req.host = parsed.Host
				}
				if parsed.Path != "" {
					req.path = strings.TrimPrefix(parsed.Path, "/")
				}
				if parsed.User != nil {
					if u := parsed.User.Username(); u != "" {
						req.username = u
					}
					if p, ok := parsed.User.Password(); ok {
						req.password = p
					}
				}
			}
		}
	}
	if err := scanner.Err(); err != nil {
		return gitCredentialRequest{}, err
	}
	return req, nil
}

func resolveGitHTTPCredential(ctx context.Context, authEnv map[string]string, target *url.URL) (gitcore.HTTPCredential, bool, error) {
	if target != nil && target.User != nil {
		if username := target.User.Username(); username != "" {
			if password, ok := target.User.Password(); ok && password != "" {
				return gitcore.HTTPCredential{Username: username, Password: password}, true, nil
			}
		}
	}
	if cred, found := gitcore.LookupEnvCredential(authEnv); found {
		return cred, true, nil
	}
	if cred, found, err := lookupGitCredstore(ctx, target); err != nil || found {
		return cred, found, err
	}
	return gitcore.LookupFileCredential(authEnv, target)
}

func lookupGitCredstore(ctx context.Context, target *url.URL) (gitcore.HTTPCredential, bool, error) {
	if target == nil {
		return gitcore.HTTPCredential{}, false, nil
	}
	providerID := gitcore.NormalizeGitCredentialProviderID(target.Hostname())
	if providerID == "" {
		return gitcore.HTTPCredential{}, false, nil
	}
	cred, err := credstore.Read(ctx, providerID)
	if err != nil || cred == nil {
		return gitcore.HTTPCredential{}, false, err
	}
	switch cred.Type {
	case credstore.CredentialOAuth:
		if cred.Access != "" {
			return gitcore.HTTPCredential{Username: "x-access-token", Password: cred.Access}, true, nil
		}
	case credstore.CredentialAPIKey:
		if cred.Key != "" {
			username := "x-access-token"
			if cred.Metadata != nil {
				if u, ok := cred.Metadata["username"].(string); ok && strings.TrimSpace(u) != "" {
					username = strings.TrimSpace(u)
				}
			}
			return gitcore.HTTPCredential{Username: username, Password: cred.Key}, true, nil
		}
	}
	return gitcore.HTTPCredential{}, false, nil
}

func saveGitCredstore(ctx context.Context, providerID, username, secret string) error {
	_, err := credstore.Modify(ctx, providerID, func(_ *credstore.Credential) (*credstore.Credential, error) {
		return &credstore.Credential{
			Type: credstore.CredentialAPIKey,
			Key:  secret,
			Metadata: map[string]any{
				"username": username,
			},
		}, nil
	})
	return err
}

func isInteractiveGitAuth(ctx context.Context, execSess *ExecutionSession, hc interp.HandlerContext) bool {
	if execSess == nil {
		return false
	}
	tty := execSess.StreamTTY(ctx, hc)
	return tty.Stdin && tty.Stdout
}

func nonInteractiveGitAuthMessage(host string) string {
	return fmt.Sprintf(
		"authentication required for %s; run interactively to sign in, set GITHUB_TOKEN/GIT_HTTP_TOKEN, or pipe credentials into 'git credential approve'",
		host,
	)
}

const (
	githubPATCreationURL = "https://github.com/settings/tokens/new?scopes=repo&description=Kabibi"

	// Dedicated Kabibi GitHub OAuth App credentials (separate from github-copilot).
	// Using a classic OAuth App with scope=repo lets users authorize once for all
	// accessible repos without per-account/per-org GitHub App installations.
	// Per RFC 8252 §8.5, client_secret embedded in a native public client is a
	// non-confidential app credential, not a user token. Expiring user tokens
	// are disabled on this app so refresh does not require a secret exchange.
	defaultGitHubOAuthClientID     = "Ov23liuh1e0fr3LZKwWQ"
	defaultGitHubOAuthClientSecret = "04c10df7994a7c9752a56aae46e139a0ee793225"
)

func oauthConfigValue(dir string, configPairs []string, host, option string) string {
	specificKey := strings.ToLower("credential.https://" + host + "." + option)
	genericKey := strings.ToLower("credential." + option)
	for i := len(configPairs) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(configPairs[i], "=")
		if !ok {
			continue
		}
		lk := strings.ToLower(strings.TrimSpace(k))
		if lk == specificKey || lk == genericKey {
			if trimmed := strings.TrimSpace(v); trimmed != "" {
				return trimmed
			}
		}
	}
	if strings.TrimSpace(dir) != "" {
		if repo, err := gitcore.Open(dir); err == nil {
			if val, found, err := repo.ConfigValue("credential", option); err == nil && found {
				if trimmed := strings.TrimSpace(val); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}

func oauthClientIDFromConfig(configPairs []string, host string) string {
	return oauthConfigValue("", configPairs, host, "oauthClientId")
}

func oauthScopesFromConfig(configPairs []string, host string) string {
	if scopes := oauthConfigValue("", configPairs, host, "oauthScopes"); scopes != "" {
		return scopes
	}
	return "repo"
}

func resolveGitPromptTerminal(ctx context.Context, hc interp.HandlerContext) ai.TerminalSession {
	if t := commandTerminalFromContext(ctx); t != nil {
		return newCommandTerminalSession(t, hc.Stderr, true)
	}
	return &ai.StdioTerminalSession{
		Reader: hc.Stdin,
		Writer: hc.Stderr,
		TTY:    true,
	}
}

func promptGitCredential(ctx context.Context, hc interp.HandlerContext, target *url.URL, dir string, configPairs []string, hadCredential bool) (gitcore.HTTPCredential, bool, error) {
	if target == nil {
		return gitcore.HTTPCredential{}, false, nil
	}
	host := strings.ToLower(strings.TrimSpace(target.Hostname()))
	if host == "" {
		return gitcore.HTTPCredential{}, false, nil
	}
	providerID := gitcore.NormalizeGitCredentialProviderID(host)

	term := resolveGitPromptTerminal(ctx, hc)

	if hadCredential {
		fmt.Fprintf(hc.Stderr, "git: authentication rejected for %s.\n", host)
	} else {
		fmt.Fprintf(hc.Stderr, "git: authentication required for %s.\n", host)
	}

	// On native/Node/Android hosts, default to GitHub loopback OAuth + PKCE
	// (falling back to RFC 8628 Device Flow for headless/airgapped runs, then
	// masked PAT input). Browser hosts skip directly to the pre-filled PAT link
	// because github.com/login/* omits CORS headers.
	clientID := oauthConfigValue(dir, configPairs, host, "oauthClientId")
	clientSecret := oauthConfigValue(dir, configPairs, host, "oauthClientSecret")
	if clientID == "" && host == "github.com" {
		clientID = defaultGitHubOAuthClientID
		clientSecret = defaultGitHubOAuthClientSecret
	}
	if platform.HostOS() != "browser" && clientID != "" && strings.Contains(host, "github") {
		scopes := oauthConfigValue(dir, configPairs, host, "oauthScopes")
		if scopes == "" {
			scopes = "repo"
		}
		baseURL := "https://" + host
		var (
			token string
			err   error
		)
		if clientSecret != "" {
			token, err = runGitHubLoopbackOAuthFlow(ctx, term, baseURL, clientID, clientSecret, scopes, http.DefaultClient, nil)
			if err != nil && !errors.Is(err, ai.ErrAuthCancelled) {
				fmt.Fprintf(hc.Stderr, "git: browser OAuth failed (%v); falling back to device flow.\n", err)
			}
		}
		if token == "" && !errors.Is(err, ai.ErrAuthCancelled) {
			token, err = runGitHubDeviceFlow(ctx, term, baseURL, clientID, scopes, http.DefaultClient)
		}
		if err == nil && token != "" {
			if _, saveErr := credstore.Modify(ctx, providerID, func(_ *credstore.Credential) (*credstore.Credential, error) {
				return &credstore.Credential{
					Type:   credstore.CredentialOAuth,
					Access: token,
					Metadata: map[string]any{
						"client_id": clientID,
						"scope":     scopes,
						"username":  "x-access-token",
					},
				}, nil
			}); saveErr != nil {
				return gitcore.HTTPCredential{}, false, saveErr
			}
			if credstore.IsVolatile() {
				fmt.Fprintln(hc.Stderr, "warning: persistent browser storage unavailable; credential kept in memory for this session only")
			}
			return gitcore.HTTPCredential{Username: "x-access-token", Password: token}, true, nil
		}
		if errors.Is(err, ai.ErrAuthCancelled) {
			return gitcore.HTTPCredential{}, false, err
		}
		fmt.Fprintf(hc.Stderr, "git: device flow failed (%v); falling back to token prompt.\n", err)
	}

	if host == "github.com" {
		fmt.Fprintf(hc.Stderr, "Create a token at %s\n", ai.FormatClickableURL(githubPATCreationURL))
		token, err := ai.PromptLine(ctx, term, "", fmt.Sprintf("Token for '%s'", host), true)
		if err != nil {
			return gitcore.HTTPCredential{}, false, err
		}
		token = strings.TrimSpace(token)
		if token == "" {
			return gitcore.HTTPCredential{}, false, nil
		}
		if err := saveGitCredstore(ctx, providerID, "x-access-token", token); err != nil {
			return gitcore.HTTPCredential{}, false, err
		}
		if credstore.IsVolatile() {
			fmt.Fprintln(hc.Stderr, "warning: persistent browser storage unavailable; credential kept in memory for this session only")
		}
		return gitcore.HTTPCredential{Username: "x-access-token", Password: token}, true, nil
	}

	// ai.PromptLine appends ": " automatically, so omit trailing colons here.
	username, err := ai.PromptLine(ctx, term, "", fmt.Sprintf("Username for '%s' [x-access-token]", host), false)
	if err != nil {
		return gitcore.HTTPCredential{}, false, err
	}
	username = strings.TrimSpace(username)
	if username == "" {
		username = "x-access-token"
	}
	token, err := ai.PromptLine(ctx, term, "", fmt.Sprintf("Token or password for '%s'", host), true)
	if err != nil {
		return gitcore.HTTPCredential{}, false, err
	}
	token = strings.TrimSpace(token)
	if token == "" {
		return gitcore.HTTPCredential{}, false, nil
	}
	if err := saveGitCredstore(ctx, providerID, username, token); err != nil {
		return gitcore.HTTPCredential{}, false, err
	}
	if credstore.IsVolatile() {
		fmt.Fprintln(hc.Stderr, "warning: persistent browser storage unavailable; credential kept in memory for this session only")
	}
	return gitcore.HTTPCredential{Username: username, Password: token}, true, nil
}

// runGitHubLoopbackOAuthFlow performs GitHub's authorization-code loopback flow
// (http://127.0.0.1:<port>/) with PKCE S256 and client_secret exchange.
// onReady, when non-nil, is called with the full authorize URL and redirect URI.
func runGitHubLoopbackOAuthFlow(
	ctx context.Context,
	term ai.TerminalSession,
	baseURL string,
	clientID string,
	clientSecret string,
	scopes string,
	client *http.Client,
	onReady func(authURL, redirectURI string),
) (string, error) {
	if client == nil {
		client = http.DefaultClient
	}
	baseURL = strings.TrimRight(baseURL, "/")

	verifier, challenge, err := ai.GeneratePKCE()
	if err != nil {
		return "", err
	}
	var stateBytes [16]byte
	if _, err := rand.Read(stateBytes[:]); err != nil {
		return "", fmt.Errorf("generate OAuth state: %w", err)
	}
	state := hex.EncodeToString(stateBytes[:])

	cb, err := ai.StartLoopbackCallbackServer(ctx, ai.LoopbackCallbackOptions[string]{
		ProviderName: "GitHub",
		Host:         "127.0.0.1",
		Port:         0,
		Path:         "/",
		RedirectHost: "127.0.0.1",
		State:        state,
		Complete: func(_ *http.Request, code string) (string, error) {
			return code, nil
		},
	})
	if err != nil {
		return "", err
	}
	defer cb.Close()

	if scopes == "" {
		scopes = "repo"
	}
	params := url.Values{
		"client_id":             {clientID},
		"redirect_uri":          {cb.RedirectURI},
		"scope":                 {scopes},
		"state":                 {state},
		"code_challenge":        {challenge},
		"code_challenge_method": {"S256"},
	}
	authURL := baseURL + "/login/oauth/authorize?" + params.Encode()
	if onReady != nil {
		onReady(authURL, cb.RedirectURI)
	} else if opener, ok := term.(ai.BrowserURLOpener); ok {
		_ = opener.OpenURL(authURL)
	}
	_, _ = fmt.Fprintf(term, "Authorize in your browser: %s\n", ai.FormatClickableURL(authURL))

	code, err := ai.WaitForCallbackOrManualInput(
		ctx,
		term,
		cb,
		"Waiting for browser redirect (or paste redirect URL / code)",
		func(input string) (string, error) {
			trimmed := strings.TrimSpace(input)
			if trimmed == "" {
				return "", errors.New("empty authorization code")
			}
			if parsed, parseErr := url.Parse(trimmed); parseErr == nil && (parsed.Scheme == "http" || parsed.Scheme == "https") {
				if c := parsed.Query().Get("code"); c != "" {
					if s := parsed.Query().Get("state"); s != "" && s != state {
						return "", errors.New("OAuth state mismatch")
					}
					return c, nil
				}
			}
			return trimmed, nil
		},
	)
	if err != nil {
		return "", err
	}

	form := url.Values{
		"client_id":     {clientID},
		"client_secret": {clientSecret},
		"code":          {code},
		"redirect_uri":  {cb.RedirectURI},
		"code_verifier": {verifier},
	}
	req, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		baseURL+"/login/oauth/access_token",
		strings.NewReader(form.Encode()),
	)
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return "", err
	}
	var tok githubDeviceTokenResponse
	if err := json.Unmarshal(body, &tok); err != nil {
		return "", fmt.Errorf("decode OAuth token response: %w", err)
	}
	if tok.AccessToken == "" {
		msg := tok.ErrorDesc
		if msg == "" {
			msg = tok.Error
		}
		if msg == "" {
			msg = fmt.Sprintf("HTTP %d", resp.StatusCode)
		}
		return "", fmt.Errorf("OAuth token exchange failed: %s", msg)
	}
	return tok.AccessToken, nil
}

type githubDeviceCodeResponse struct {
	DeviceCode      string `json:"device_code"`
	UserCode        string `json:"user_code"`
	VerificationURI string `json:"verification_uri"`
	ExpiresIn       int    `json:"expires_in"`
	Interval        int    `json:"interval"`
	Error           string `json:"error"`
	ErrorDesc       string `json:"error_description"`
}

type githubDeviceTokenResponse struct {
	AccessToken string `json:"access_token"`
	TokenType   string `json:"token_type"`
	Scope       string `json:"scope"`
	Error       string `json:"error"`
	ErrorDesc   string `json:"error_description"`
	Interval    int    `json:"interval"`
}

// runGitHubDeviceFlow runs RFC 8628 device authorization against baseURL
// (e.g. "https://github.com") using Kabibi's shared ai.PollDeviceCodeFlow helper.
func runGitHubDeviceFlow(
	ctx context.Context,
	term ai.TerminalSession,
	baseURL string,
	clientID string,
	scopes string,
	client *http.Client,
) (string, error) {
	if client == nil {
		client = http.DefaultClient
	}
	baseURL = strings.TrimRight(baseURL, "/")
	form := url.Values{
		"client_id": {clientID},
		"scope":     {scopes},
	}
	req, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		baseURL+"/login/device/code",
		strings.NewReader(form.Encode()),
	)
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return "", err
	}
	var codeResp githubDeviceCodeResponse
	if err := json.Unmarshal(body, &codeResp); err != nil {
		return "", fmt.Errorf("decode device code response: %w", err)
	}
	if resp.StatusCode >= 400 || codeResp.Error != "" {
		msg := codeResp.ErrorDesc
		if msg == "" {
			msg = codeResp.Error
		}
		if msg == "" {
			msg = fmt.Sprintf("HTTP %d", resp.StatusCode)
		}
		return "", fmt.Errorf("device code request failed: %s", msg)
	}
	if codeResp.DeviceCode == "" || codeResp.UserCode == "" {
		return "", errors.New("incomplete device code response from GitHub")
	}
	if !strings.HasPrefix(codeResp.VerificationURI, "https://") && !strings.HasPrefix(codeResp.VerificationURI, "http://") {
		return "", fmt.Errorf("invalid verification URI: %q", codeResp.VerificationURI)
	}

	_, _ = fmt.Fprintf(term, "Open %s and enter code: %s\n", ai.FormatClickableURL(codeResp.VerificationURI), codeResp.UserCode)

	return ai.PollDeviceCodeFlow(ctx, ai.DeviceCodePollOptions[string]{
		IntervalSeconds:  codeResp.Interval,
		ExpiresInSeconds: codeResp.ExpiresIn,
		WaitBeforeFirst:  true,
		Poll: func(pollCtx context.Context) (ai.DeviceCodePollResult[string], error) {
			pollForm := url.Values{
				"client_id":   {clientID},
				"device_code": {codeResp.DeviceCode},
				"grant_type":  {"urn:ietf:params:oauth:grant-type:device_code"},
			}
			pollReq, pollErr := http.NewRequestWithContext(
				pollCtx,
				http.MethodPost,
				baseURL+"/login/oauth/access_token",
				strings.NewReader(pollForm.Encode()),
			)
			if pollErr != nil {
				return ai.DeviceCodePollResult[string]{}, pollErr
			}
			pollReq.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			pollReq.Header.Set("Accept", "application/json")

			pollResp, pollErr := client.Do(pollReq)
			if pollErr != nil {
				return ai.DeviceCodePollResult[string]{}, pollErr
			}
			defer pollResp.Body.Close()
			pollBody, pollErr := io.ReadAll(pollResp.Body)
			if pollErr != nil {
				return ai.DeviceCodePollResult[string]{}, pollErr
			}
			var tok githubDeviceTokenResponse
			if err := json.Unmarshal(pollBody, &tok); err != nil {
				return ai.DeviceCodePollResult[string]{}, fmt.Errorf("decode device token response: %w", err)
			}
			if tok.AccessToken != "" {
				return ai.DeviceCodePollResult[string]{
					Status: ai.DevicePollComplete,
					Value:  tok.AccessToken,
				}, nil
			}
			switch tok.Error {
			case "authorization_pending":
				return ai.DeviceCodePollResult[string]{Status: ai.DevicePollPending}, nil
			case "slow_down":
				return ai.DeviceCodePollResult[string]{
					Status:          ai.DevicePollSlowDown,
					IntervalSeconds: tok.Interval,
				}, nil
			default:
				msg := tok.ErrorDesc
				if msg == "" {
					msg = tok.Error
				}
				return ai.DeviceCodePollResult[string]{
					Status:  ai.DevicePollFailed,
					Message: msg,
				}, nil
			}
		},
	})
}
