package shell

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"github.com/spf13/pflag"
	"mvdan.cc/sh/v3/interp"
)

const curlVersionString = "curl (kabibi builtin) 1.0.0"

type curlOptions struct {
	method         string
	headers        []string
	data           []string
	dataRaw        []string
	dataBinary     []string
	output         string
	remoteName     bool
	include        bool
	head           bool
	dumpHeader     string
	location       bool
	fail           bool
	silent         bool
	showError      bool
	verbose        bool
	insecure       bool
	userAgent      string
	referer        string
	user           string
	maxTime        float64
	connectTimeout float64
	help           bool
	version        bool
}

func newCurlFlagSet(opts *curlOptions) *pflag.FlagSet {
	fs := pflag.NewFlagSet("curl", pflag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.SortFlags = false

	fs.StringVarP(&opts.method, "request", "X", "", "Specify request method to use")
	fs.StringArrayVarP(&opts.headers, "header", "H", nil, "Pass custom header(s) to server")
	fs.StringArrayVarP(&opts.data, "data", "d", nil, "HTTP POST data")
	fs.StringArrayVar(&opts.dataRaw, "data-raw", nil, "HTTP POST data, '@' allowed")
	fs.StringArrayVar(&opts.dataBinary, "data-binary", nil, "HTTP POST binary data")
	fs.StringVarP(&opts.output, "output", "o", "", "Write to file instead of stdout")
	fs.BoolVarP(&opts.remoteName, "remote-name", "O", false, "Write output to a file named as the remote file")
	fs.BoolVarP(&opts.include, "include", "i", false, "Include protocol response headers in the output")
	fs.BoolVarP(&opts.head, "head", "I", false, "Show document info only (HEAD request)")
	fs.StringVarP(&opts.dumpHeader, "dump-header", "D", "", "Write the received headers to <filename>")
	fs.BoolVarP(&opts.location, "location", "L", false, "Follow redirects")
	fs.BoolVarP(&opts.fail, "fail", "f", false, "Fail fast with no output on HTTP errors")
	fs.BoolVarP(&opts.silent, "silent", "s", false, "Silent mode")
	fs.BoolVarP(&opts.showError, "show-error", "S", false, "Show error even when -s is used")
	fs.BoolVarP(&opts.verbose, "verbose", "v", false, "Make the operation more talkative")
	fs.BoolVarP(&opts.insecure, "insecure", "k", false, "Allow insecure server connections")
	fs.StringVarP(&opts.userAgent, "user-agent", "A", "", "Send User-Agent <name> to server")
	fs.StringVarP(&opts.referer, "referer", "e", "", "Referrer URL")
	fs.StringVarP(&opts.user, "user", "u", "", "Server user and password (user:password)")
	fs.Float64VarP(&opts.maxTime, "max-time", "m", 0, "Maximum time allowed for transfer (seconds)")
	fs.Float64Var(&opts.connectTimeout, "connect-timeout", 0, "Maximum time allowed for connection (seconds)")
	fs.BoolVarP(&opts.help, "help", "h", false, "Show help for curl")
	fs.BoolVarP(&opts.version, "version", "V", false, "Show version number and quit")

	return fs
}

func newCurlFlagSetForCompletion() *pflag.FlagSet {
	var opts curlOptions
	return newCurlFlagSet(&opts)
}

func init() {
	commandSyntaxRegistry["curl"] = func() runtimeFlagSet {
		return pflagPathSet(newCurlFlagSetForCompletion())
	}
}

func curlBuiltinMiddleware(next interp.ExecHandlerFunc) interp.ExecHandlerFunc {
	return func(ctx context.Context, args []string) error {
		if len(args) == 0 || args[0] != "curl" {
			return next(ctx, args)
		}
		hc := interp.HandlerCtx(ctx)
		return runCurlBuiltin(ctx, hc, args[1:])
	}
}

func runCurlBuiltin(ctx context.Context, hc interp.HandlerContext, args []string) error {
	var opts curlOptions
	fs := newCurlFlagSet(&opts)
	if err := fs.Parse(args); err != nil {
		fmt.Fprintf(hc.Stderr, "curl: %v\n", err)
		return interp.ExitStatus(2)
	}

	if opts.help {
		writeCurlHelp(hc.Stdout, fs)
		return nil
	}
	if opts.version {
		fmt.Fprintln(hc.Stdout, curlVersionString)
		return nil
	}

	urls := fs.Args()
	if len(urls) == 0 {
		fmt.Fprintln(hc.Stderr, "curl: no URL specified")
		fmt.Fprintln(hc.Stderr, "curl: try 'curl --help' for more information")
		return interp.ExitStatus(2)
	}

	var bodyBytes []byte
	hasBody := false
	if len(opts.data) > 0 || len(opts.dataRaw) > 0 || len(opts.dataBinary) > 0 {
		var err error
		bodyBytes, err = assembleCurlBody(hc, &opts)
		if err != nil {
			if !opts.silent || opts.showError {
				fmt.Fprintf(hc.Stderr, "curl: %v\n", err)
			}
			return interp.ExitStatus(26)
		}
		hasBody = true
	}

	method := strings.ToUpper(strings.TrimSpace(opts.method))
	if method == "" {
		if opts.head {
			method = http.MethodHead
		} else if hasBody {
			method = http.MethodPost
		} else {
			method = http.MethodGet
		}
	}

	reqCtx := ctx
	var cancel context.CancelFunc
	if opts.maxTime > 0 {
		reqCtx, cancel = context.WithTimeout(ctx, time.Duration(opts.maxTime*float64(time.Second)))
		defer cancel()
	}

	client := buildCurlHTTPClient(&opts)
	defer client.CloseIdleConnections()

	for _, rawURL := range urls {
		if err := executeCurlTransfer(reqCtx, hc, client, method, rawURL, bodyBytes, hasBody, &opts); err != nil {
			return err
		}
	}
	return nil
}

func buildCurlHTTPClient(opts *curlOptions) *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	if opts.insecure {
		if transport.TLSClientConfig == nil {
			transport.TLSClientConfig = &tls.Config{InsecureSkipVerify: true}
		} else {
			transport.TLSClientConfig = transport.TLSClientConfig.Clone()
			transport.TLSClientConfig.InsecureSkipVerify = true
		}
	}
	if opts.connectTimeout > 0 {
		dialer := &net.Dialer{
			Timeout:   time.Duration(opts.connectTimeout * float64(time.Second)),
			KeepAlive: 30 * time.Second,
		}
		transport.DialContext = dialer.DialContext
	}

	client := &http.Client{
		Transport: transport,
	}
	if !opts.location {
		client.CheckRedirect = func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		}
	}
	return client
}

func assembleCurlBody(hc interp.HandlerContext, opts *curlOptions) ([]byte, error) {
	parts := make([][]byte, 0, len(opts.data)+len(opts.dataRaw)+len(opts.dataBinary))
	for _, item := range opts.data {
		b, err := readCurlDataItem(hc, item, true, true)
		if err != nil {
			return nil, err
		}
		parts = append(parts, b)
	}
	for _, item := range opts.dataRaw {
		parts = append(parts, []byte(item))
	}
	for _, item := range opts.dataBinary {
		b, err := readCurlDataItem(hc, item, true, false)
		if err != nil {
			return nil, err
		}
		parts = append(parts, b)
	}
	return bytes.Join(parts, []byte("&")), nil
}

func readCurlDataItem(hc interp.HandlerContext, item string, allowAt bool, stripNewlines bool) ([]byte, error) {
	if !allowAt || !strings.HasPrefix(item, "@") {
		return []byte(item), nil
	}
	target := item[1:]
	var raw []byte
	var err error
	if target == "-" {
		raw, err = io.ReadAll(hc.Stdin)
	} else {
		raw, err = os.ReadFile(resolveCurlPath(hc.Dir, target))
	}
	if err != nil {
		return nil, err
	}
	if stripNewlines {
		raw = bytes.ReplaceAll(raw, []byte("\r"), nil)
		raw = bytes.ReplaceAll(raw, []byte("\n"), nil)
	}
	return raw, nil
}

func executeCurlTransfer(
	ctx context.Context,
	hc interp.HandlerContext,
	client *http.Client,
	method string,
	rawURL string,
	bodyBytes []byte,
	hasBody bool,
	opts *curlOptions,
) error {
	parsedURL, err := normalizeCurlURL(rawURL)
	if err != nil {
		if !opts.silent || opts.showError {
			fmt.Fprintf(hc.Stderr, "curl: (3) invalid URL %q: %v\n", rawURL, err)
		}
		return interp.ExitStatus(3)
	}

	var bodyReader io.Reader
	if hasBody {
		bodyReader = bytes.NewReader(bodyBytes)
	}

	req, err := http.NewRequestWithContext(ctx, method, parsedURL.String(), bodyReader)
	if err != nil {
		if !opts.silent || opts.showError {
			fmt.Fprintf(hc.Stderr, "curl: %v\n", err)
		}
		return interp.ExitStatus(3)
	}

	applyCurlHeaders(req, opts, hasBody)

	if opts.verbose {
		writeCurlVerboseRequest(hc.Stderr, req)
	}

	resp, err := client.Do(req)
	if err != nil {
		if !opts.silent || opts.showError {
			fmt.Fprintf(hc.Stderr, "curl: %v\n", err)
		}
		if errors.Is(err, context.DeadlineExceeded) {
			return interp.ExitStatus(28)
		}
		return interp.ExitStatus(7)
	}
	defer resp.Body.Close()

	if opts.verbose {
		writeCurlVerboseResponse(hc.Stderr, resp)
	}

	if opts.dumpHeader != "" {
		if err := dumpCurlHeaders(hc, opts.dumpHeader, resp); err != nil {
			if !opts.silent || opts.showError {
				fmt.Fprintf(hc.Stderr, "curl: %v\n", err)
			}
			return interp.ExitStatus(23)
		}
	}

	if opts.fail && resp.StatusCode >= 400 {
		_, _ = io.Copy(io.Discard, resp.Body)
		if !opts.silent || opts.showError {
			fmt.Fprintf(hc.Stderr, "curl: (22) The requested URL returned error: %s\n", resp.Status)
		}
		return interp.ExitStatus(22)
	}

	outWriter, closeOut, err := openCurlOutput(hc, parsedURL, opts)
	if err != nil {
		if !opts.silent || opts.showError {
			fmt.Fprintf(hc.Stderr, "curl: %v\n", err)
		}
		return interp.ExitStatus(23)
	}
	if closeOut != nil {
		defer closeOut()
	}

	if opts.include || opts.head {
		if err := writeCurlResponseHeaders(outWriter, resp); err != nil {
			if !opts.silent || opts.showError {
				fmt.Fprintf(hc.Stderr, "curl: write error: %v\n", err)
			}
			return interp.ExitStatus(23)
		}
	}

	if !opts.head && method != http.MethodHead {
		if _, err := io.Copy(outWriter, resp.Body); err != nil {
			if !opts.silent || opts.showError {
				fmt.Fprintf(hc.Stderr, "curl: read body: %v\n", err)
			}
			return interp.ExitStatus(18)
		}
	}

	return nil
}

func normalizeCurlURL(rawURL string) (*url.URL, error) {
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil, err
	}
	if u.Scheme == "" {
		u, err = url.Parse("http://" + rawURL)
		if err != nil {
			return nil, err
		}
	}
	if u.Host == "" {
		return nil, fmt.Errorf("missing host")
	}
	return u, nil
}

func applyCurlHeaders(req *http.Request, opts *curlOptions, hasBody bool) {
	hasContentType := false
	for _, h := range opts.headers {
		if name, val, ok := strings.Cut(h, ":"); ok {
			key := strings.TrimSpace(name)
			value := strings.TrimLeft(val, " \t")
			if strings.EqualFold(key, "Host") {
				req.Host = value
				continue
			}
			if strings.EqualFold(key, "Content-Type") {
				hasContentType = true
			}
			if value == "" {
				req.Header.Del(key)
				continue
			}
			req.Header.Add(key, value)
			continue
		}
		if name, ok := strings.CutSuffix(h, ";"); ok {
			key := strings.TrimSpace(name)
			if key != "" {
				req.Header.Set(key, "")
			}
		}
	}

	if opts.userAgent != "" {
		req.Header.Set("User-Agent", opts.userAgent)
	} else if req.Header.Get("User-Agent") == "" {
		req.Header.Set("User-Agent", "kabibi-curl/1.0")
	}
	if opts.referer != "" {
		req.Header.Set("Referer", opts.referer)
	}
	if opts.user != "" {
		user, pass, _ := strings.Cut(opts.user, ":")
		req.SetBasicAuth(user, pass)
	}
	if hasBody && !hasContentType {
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
}

func openCurlOutput(hc interp.HandlerContext, parsedURL *url.URL, opts *curlOptions) (io.Writer, func(), error) {
	if opts.output != "" {
		if opts.output == "-" {
			return hc.Stdout, nil, nil
		}
		return createCurlOutputFile(resolveCurlPath(hc.Dir, opts.output))
	}
	if opts.remoteName {
		base := path.Base(parsedURL.Path)
		if base == "" || base == "." || base == "/" {
			return nil, nil, fmt.Errorf("remote file name has no length")
		}
		return createCurlOutputFile(resolveCurlPath(hc.Dir, base))
	}
	return hc.Stdout, nil, nil
}

func createCurlOutputFile(target string) (io.Writer, func(), error) {
	f, err := os.Create(target)
	if err != nil {
		return nil, nil, err
	}
	return f, func() { _ = f.Close() }, nil
}

func dumpCurlHeaders(hc interp.HandlerContext, target string, resp *http.Response) error {
	if target == "-" {
		return writeCurlResponseHeaders(hc.Stdout, resp)
	}
	f, err := os.Create(resolveCurlPath(hc.Dir, target))
	if err != nil {
		return err
	}
	defer f.Close()
	return writeCurlResponseHeaders(f, resp)
}

func writeCurlResponseHeaders(w io.Writer, resp *http.Response) error {
	if _, err := fmt.Fprintf(w, "%s %s\r\n", resp.Proto, resp.Status); err != nil {
		return err
	}
	if err := resp.Header.Write(w); err != nil {
		return err
	}
	_, err := io.WriteString(w, "\r\n")
	return err
}

func writeCurlVerboseRequest(w io.Writer, req *http.Request) {
	uri := req.URL.RequestURI()
	host := req.Host
	if host == "" {
		host = req.URL.Host
	}
	fmt.Fprintf(w, "* Requesting %s\n", req.URL.String())
	fmt.Fprintf(w, "> %s %s %s\n", req.Method, uri, req.Proto)
	fmt.Fprintf(w, "> Host: %s\n", host)
	for k, vals := range req.Header {
		for _, v := range vals {
			fmt.Fprintf(w, "> %s: %s\n", k, v)
		}
	}
	fmt.Fprintln(w, ">")
}

func writeCurlVerboseResponse(w io.Writer, resp *http.Response) {
	fmt.Fprintf(w, "< %s %s\n", resp.Proto, resp.Status)
	for k, vals := range resp.Header {
		for _, v := range vals {
			fmt.Fprintf(w, "< %s: %s\n", k, v)
		}
	}
	fmt.Fprintln(w, "<")
}

func resolveCurlPath(dir, p string) string {
	if filepath.IsAbs(p) || dir == "" {
		return p
	}
	return filepath.Join(dir, p)
}

func writeCurlHelp(w io.Writer, fs *pflag.FlagSet) {
	fmt.Fprintln(w, "Usage: curl [options...] <url>...")
	fmt.Fprintln(w, "")
	fmt.Fprintln(w, "Kabibi built-in HTTP transfer command.")
	fmt.Fprintln(w, "")
	fmt.Fprintln(w, "Options:")
	fmt.Fprint(w, fs.FlagUsages())
}
