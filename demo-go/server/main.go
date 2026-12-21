//go:build wasip1

package main

import (
	"fmt"
	"net/http"
	"os"
)

const about = `demo-go/server — Static HTTP file server running inside Rusticated WASM.

Proves inbound TCP listeners (net_open / net_accept), directory/file streaming
via standard Go net/http.FileServer, and browser virtual-network HTTP exposure
(<port>.kabi.bi / cross-tab BroadcastChannel).

Usage: server [root] [--addr host:port]
Defaults to serving "." on 127.0.0.1:8080.
`

func main() {
	args := os.Args[1:]
	addr := "127.0.0.1:8080"
	root := "."

	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "-h", "--help":
			fmt.Fprint(os.Stdout, about)
			return
		case "--addr":
			if i+1 < len(args) {
				addr = args[i+1]
				i++
			}
		default:
			if root == "." {
				root = args[i]
			}
		}
	}

	fs := http.FileServer(http.Dir(root))
	http.Handle("/", fs)

	fmt.Fprintf(os.Stderr, "server: serving %s on %s\n", root, addr)
	if err := http.ListenAndServe(addr, nil); err != nil {
		fmt.Fprintf(os.Stderr, "server: %v\n", err)
		os.Exit(1)
	}
}
