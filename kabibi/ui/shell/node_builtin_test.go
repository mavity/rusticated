package shell

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/interp"
	"mvdan.cc/sh/v3/syntax"
)

func runShellForNodeTest(t *testing.T, ctx context.Context, dir string, stdin string, script string, envExtra ...string) (stdout, stderr string, code int) {
	t.Helper()
	var outBuf, errBuf bytes.Buffer
	envPairs := append(os.Environ(), envExtra...)
	parsed, err := syntax.NewParser().Parse(strings.NewReader(script), "test.sh")
	if err != nil {
		t.Fatalf("parse shell script %q: %v", script, err)
	}
	runner, err := createRunnerWithEnv(
		ctx,
		strings.NewReader(stdin),
		&outBuf,
		&errBuf,
		dir,
		expand.ListEnviron(envPairs...),
		nil,
	)
	if err != nil {
		t.Fatalf("createRunnerWithEnv: %v", err)
	}
	err = runner.Run(ctx, parsed)
	if err != nil {
		if es, ok := err.(interp.ExitStatus); ok {
			code = int(es)
		} else {
			code = 1
			errBuf.WriteString(err.Error())
		}
	}
	return outBuf.String(), errBuf.String(), code
}

func TestNodeBuiltinCLIAndStdlib(t *testing.T) {
	dir := t.TempDir()
	ctx := context.Background()

	t.Run("version", func(t *testing.T) {
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", "node -v")
		if code != 0 || !strings.Contains(out, "go-quickjs") {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("eval_and_print", func(t *testing.T) {
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", `node -p "1 + 2 * 3"`)
		if code != 0 || strings.TrimSpace(out) != "7" {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("check_syntax", func(t *testing.T) {
		_, _, code := runShellForNodeTest(t, ctx, dir, "", `node -c -e "const x = 1;"`)
		if code != 0 {
			t.Fatalf("expected valid syntax exit 0, got %d", code)
		}
		_, _, code = runShellForNodeTest(t, ctx, dir, "", `node -c -e "const x = ;"`)
		if code == 0 {
			t.Fatalf("expected invalid syntax exit != 0")
		}
	})

	t.Run("stdin", func(t *testing.T) {
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "console.log('from-stdin', 42)\n", "node")
		if code != 0 || strings.TrimSpace(out) != "from-stdin 42" {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("core_builtins", func(t *testing.T) {
		script := `
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const events = require('node:events');
const crypto = require('node:crypto');
const zlib = require('node:zlib');
const { Buffer } = require('node:buffer');

const p = path.join(process.cwd(), 'hello.txt');
fs.writeFileSync(p, 'hello quickjs');
assert.strictEqual(fs.readFileSync(p, 'utf8'), 'hello quickjs');

const ee = new events.EventEmitter();
let got = null;
ee.on('ping', (v) => { got = v; });
ee.emit('ping', 'pong');
assert.strictEqual(got, 'pong');

const hash = crypto.createHash('sha256').update('abc').digest('hex');
assert.strictEqual(hash, 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');

const gz = zlib.gzipSync(Buffer.from('compress-me'));
assert.strictEqual(zlib.gunzipSync(gz).toString('utf8'), 'compress-me');

console.log('STDLIB_OK');
`
		f := filepath.Join(dir, "stdlib_test.js")
		if err := os.WriteFile(f, []byte(script), 0o644); err != nil {
			t.Fatal(err)
		}
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", "node stdlib_test.js")
		if code != 0 || !strings.Contains(out, "STDLIB_OK") {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("process_exit_unwinds", func(t *testing.T) {
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", `node -e "console.log('before'); process.exit(42); console.log('after')"`)
		if code != 42 || !strings.Contains(out, "before") || strings.Contains(out, "after") {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("shebang_execution", func(t *testing.T) {
		f := filepath.Join(dir, "shebang_hi")
		if err := os.WriteFile(f, []byte("#!/usr/bin/env node\nconsole.log('SHEBANG_OK', process.argv[2]);\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", "./shebang_hi world")
		if code != 0 || !strings.Contains(out, "SHEBANG_OK world") {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("child_process_mvdan_sh", func(t *testing.T) {
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", `node -e "const cp = require('node:child_process'); console.log(cp.execSync('echo CP_OK', { encoding: 'utf8' }).trim());"`)
		if code != 0 || strings.TrimSpace(out) != "CP_OK" {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("commonjs_relative_and_json", func(t *testing.T) {
		if err := os.WriteFile(filepath.Join(dir, "helper.js"), []byte("module.exports = { add: (a, b) => a + b };\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "data.json"), []byte(`{"name":"kabibi"}`), 0o644); err != nil {
			t.Fatal(err)
		}
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", `node -e "const h = require('./helper'); const d = require('./data.json'); console.log(h.add(2, 3), d.name);"`)
		if code != 0 || strings.TrimSpace(out) != "5 kabibi" {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("fetch_loopback", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "path": r.URL.Path})
		}))
		defer srv.Close()

		js := `node -e "fetch('` + srv.URL + `/ping').then(r => r.json()).then(d => console.log('FETCH_OK', d.ok, d.path))"`
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", js)
		if code != 0 || !strings.Contains(out, "FETCH_OK true /ping") {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("ctx_cancel_returns_130", func(t *testing.T) {
		cctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		defer cancel()
		_, errOut, code := runShellForNodeTest(t, cctx, dir, "", `node -e "setInterval(() => {}, 10000);"`)
		if code != 130 {
			t.Fatalf("expected exit 130 on cancel, got %d (err=%q)", code, errOut)
		}
	})

	t.Run("date_basics", func(t *testing.T) {
		out, errOut, code := runShellForNodeTest(t, ctx, dir, "", `node -e "const d = new Date(Date.UTC(2026, 0, 2, 3, 4, 5)); console.log(d.toISOString(), '|', d.toUTCString());"`)
		if code != 0 || !strings.Contains(out, "2026-01-02T03:04:05.000Z") || !strings.Contains(out, "Fri, 02 Jan 2026 03:04:05 GMT") {
			t.Fatalf("code=%d out=%q err=%q", code, out, errOut)
		}
	})

	t.Run("npm_init_and_run", func(t *testing.T) {
		proj := filepath.Join(dir, "npmproj")
		if err := os.MkdirAll(proj, 0o755); err != nil {
			t.Fatal(err)
		}
		out, errOut, code := runShellForNodeTest(t, ctx, proj, "", "npm init -y")
		if code != 0 {
			t.Fatalf("npm init failed code=%d out=%q err=%q", code, out, errOut)
		}
		pkgBytes, err := os.ReadFile(filepath.Join(proj, "package.json"))
		if err != nil {
			t.Fatalf("package.json missing: %v", err)
		}
		var pkg map[string]any
		if err := json.Unmarshal(pkgBytes, &pkg); err != nil {
			t.Fatalf("invalid package.json: %v", err)
		}
		scripts := pkg["scripts"].(map[string]any)
		scripts["hello"] = "echo NPM_RUN_OK"
		updated, _ := json.MarshalIndent(pkg, "", "  ")
		if err := os.WriteFile(filepath.Join(proj, "package.json"), updated, 0o644); err != nil {
			t.Fatal(err)
		}
		out, errOut, code = runShellForNodeTest(t, ctx, proj, "", "npm run hello")
		if code != 0 || !strings.Contains(out, "NPM_RUN_OK") {
			t.Fatalf("npm run failed code=%d out=%q err=%q", code, out, errOut)
		}
	})
}
