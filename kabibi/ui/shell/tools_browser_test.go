package shell

import (
	"bufio"
	"bytes"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/mavity/rusticated/kabibi/tools/browser"
)

func startShellMockCDP(t *testing.T) string {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hj, ok := w.(http.Hijacker)
		if !ok {
			t.Fatal("webserver doesn't support hijacking")
		}
		secKey := r.Header.Get("Sec-WebSocket-Key")
		h := sha1.Sum([]byte(secKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
		accept := base64.StdEncoding.EncodeToString(h[:])

		conn, rw, err := hj.Hijack()
		if err != nil {
			return
		}
		defer conn.Close()

		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\n" +
			"Upgrade: websocket\r\n" +
			"Connection: Upgrade\r\n" +
			"Sec-WebSocket-Accept: " + accept + "\r\n\r\n")
		_ = rw.Flush()

		for {
			var hdr [2]byte
			if _, err := io.ReadFull(rw.Reader, hdr[:]); err != nil {
				return
			}
			masked := (hdr[1] & 0x80) != 0
			length := uint64(hdr[1] & 0x7f)
			switch length {
			case 126:
				var ext [2]byte
				_, _ = io.ReadFull(rw.Reader, ext[:])
				length = uint64(binary.BigEndian.Uint16(ext[:]))
			case 127:
				var ext [8]byte
				_, _ = io.ReadFull(rw.Reader, ext[:])
				length = binary.BigEndian.Uint64(ext[:])
			}
			var mask [4]byte
			if masked {
				_, _ = io.ReadFull(rw.Reader, mask[:])
			}
			payload := make([]byte, length)
			_, _ = io.ReadFull(rw.Reader, payload)
			if masked {
				for i := range payload {
					payload[i] ^= mask[i%4]
				}
			}

			var req struct {
				ID        int64          `json:"id"`
				Method    string         `json:"method"`
				Params    map[string]any `json:"params"`
				SessionID string         `json:"sessionId"`
			}
			_ = json.Unmarshal(payload, &req)

			var res any = map[string]any{}
			switch req.Method {
			case "Target.getTargets":
				res = map[string]any{
					"targetInfos": []map[string]any{
						{"targetId": "t1", "type": "page", "title": "[🤖 main] Test", "url": "https://example.com"},
					},
				}
			case "Target.createTarget":
				res = map[string]any{"targetId": "t2"}
			case "Target.attachToTarget":
				res = map[string]any{"sessionId": "s1"}
			case "Runtime.evaluate":
				expr, _ := req.Params["expression"].(string)
				if strings.Contains(expr, "location.href") {
					res = map[string]any{
						"result": map[string]any{
							"value": map[string]any{"url": "https://example.com", "title": "Example", "vw": 1280, "vh": 800, "w": 640, "h": 480},
						},
					}
				} else if strings.Contains(expr, "scrollIntoView") {
					res = map[string]any{
						"result": map[string]any{
							"value": map[string]any{"ok": true, "x": 40, "y": 50, "w": 100, "h": 30, "desc": `button "Submit"`},
						},
					}
				} else {
					res = map[string]any{
						"result": map[string]any{"type": "string", "value": "eval_result_ok"},
					}
				}
			case "Accessibility.getFullAXTree":
				res = map[string]any{
					"nodes": []map[string]any{
						{
							"nodeId":   "1",
							"role":     map[string]any{"value": "RootWebArea"},
							"childIds": []string{"2"},
						},
						{
							"nodeId":           "2",
							"role":             map[string]any{"value": "button"},
							"name":             map[string]any{"value": "Submit"},
							"backendDOMNodeId": 1,
						},
					},
				}
			case "Page.captureScreenshot":
				img := image.NewRGBA(image.Rect(0, 0, 16, 16))
				img.Set(0, 0, color.RGBA{R: 255, A: 255})
				var b bytes.Buffer
				_ = png.Encode(&b, img)
				res = map[string]any{"data": base64.StdEncoding.EncodeToString(b.Bytes())}
			case "Browser.getVersion":
				res = map[string]any{"product": "Chrome/130.0"}
			}

			respBytes, _ := json.Marshal(map[string]any{
				"id":        req.ID,
				"sessionId": req.SessionID,
				"result":    res,
			})
			var frame bytes.Buffer
			frame.WriteByte(0x81)
			if len(respBytes) <= 125 {
				frame.WriteByte(byte(len(respBytes)))
			} else {
				frame.WriteByte(126)
				var ext [2]byte
				binary.BigEndian.PutUint16(ext[:], uint16(len(respBytes)))
				frame.Write(ext[:])
			}
			frame.Write(respBytes)
			_, _ = conn.Write(frame.Bytes())
		}
	}))
	t.Cleanup(func() {
		srv.Close()
		browser.DefaultManager().SetWebSocketURL("")
	})
	_ = bufio.NewReader
	_ = net.Dial
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http")
	browser.DefaultManager().SetWebSocketURL(wsURL)
	return wsURL
}

func TestParseWebBuiltinInvocationUsesSharedCommandSpecs(t *testing.T) {
	invocation, err := parseWebBuiltinInvocation("web", []string{"-n", "researcher", "navigate", "https://example.com"})
	if err != nil {
		t.Fatal(err)
	}
	if invocation.nickname != "researcher" || invocation.command != "open" ||
		invocation.argumentCount(0) != 1 || invocation.argument(0) != "https://example.com" {
		t.Fatalf("web invocation = %#v", invocation)
	}

	spec, ok := webSubcommand("screenshot")
	if !ok || spec.name != "shot" || !spec.positionals[0].path ||
		len(webOptionNames(spec)) != 2 || webOptionNames(spec)[0] != "--adorn" {
		t.Fatalf("screenshot syntax = %#v", spec)
	}

	invocation, err = parseWebBuiltinInvocation("cdp", []string{"--nick=researcher", "Page.getFrameTree"})
	if err != nil {
		t.Fatal(err)
	}
	if invocation.nickname != "researcher" || invocation.command != "cdp" ||
		invocation.argumentCount(0) != 1 || invocation.argument(0) != "Page.getFrameTree" {
		t.Fatalf("CDP invocation = %#v", invocation)
	}
	if _, err := parseWebBuiltinInvocation("web", []string{"unknown"}); err == nil {
		t.Fatal("unknown web subcommand was accepted")
	}
}

func TestWebShellBuiltins(t *testing.T) {
	startShellMockCDP(t)
	sh := New(ShellOptions{WorkingDir: t.TempDir()})
	defer sh.Close()

	sh.ExecuteLine(`web --nick main ax Submit`)
	blocks := sh.Blocks()
	last := blocks[len(blocks)-1]
	if !strings.Contains(last.Output.String(), `button "Submit"`) {
		t.Fatalf("expected `web ax Submit` shell builtin to output AX tree, got:\n%s", last.Output.String())
	}

	sh.ExecuteLine(`cdp --nick main Browser.getVersion`)
	blocks = sh.Blocks()
	last = blocks[len(blocks)-1]
	if !strings.Contains(last.Output.String(), "Chrome/130.0") {
		t.Fatalf("expected `cdp Browser.getVersion` shell builtin output, got:\n%s", last.Output.String())
	}
}
