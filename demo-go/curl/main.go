//go:build wasip1

package main

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"time"
)

const about = `demo-go/curl — HTTP/HTTPS GET client running inside Rusticated WASM.

Proves outbound networking, DNS resolution (net_lookup), TLS certificate
verification against OS trust roots (net_cert_verify), and streaming body
reads via standard unmodified Go net/http.

Usage: curl <url>
Writes the response body to stdout and timing diagnostics to stderr.
`

func main() {
	args := os.Args[1:]
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		fmt.Fprint(os.Stdout, about)
		if len(args) == 0 {
			os.Exit(1)
		}
		return
	}
	url := args[0]

	t0 := time.Now()
	fmt.Fprintf(os.Stderr, "[T+%.3f] starting http.Get %s\n", 0.0, url)

	resp, err := http.Get(url)
	fmt.Fprintf(os.Stderr, "[T+%.3f] http.Get returned\n", time.Since(t0).Seconds())
	if err != nil {
		fmt.Fprintf(os.Stderr, "curl: %v\n", err)
		os.Exit(1)
	}
	defer resp.Body.Close()

	if resp.StatusCode >= 400 {
		fmt.Fprintf(os.Stderr, "curl: HTTP %s\n", resp.Status)
		os.Exit(1)
	}

	_, err = io.Copy(os.Stdout, resp.Body)
	fmt.Fprintf(os.Stderr, "[T+%.3f] body copied\n", time.Since(t0).Seconds())
	if err != nil {
		fmt.Fprintf(os.Stderr, "curl: read body: %v\n", err)
		os.Exit(1)
	}
}
