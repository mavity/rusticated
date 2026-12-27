package shell

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"

	quickjs "github.com/go-quickjs/go-quickjs"
	"github.com/go-quickjs/go-quickjs/stdlib"
	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/interp"
	"mvdan.cc/sh/v3/syntax"
)

//go:embed npm_cli.js
var embeddedNpmCLIJS string

const kabibiNodeVersion = "v22.0.0-go-quickjs"

type nodeExitSentinel struct {
	code int
}

type nodeCLIOptions struct {
	showVersion bool
	showHelp    bool
	checkOnly   bool
	printResult bool
	isModule    bool
	evalCode    string
	hasEval     bool
	preloads    []string
	scriptPath  string
	scriptArgs  []string
	execArgv    []string
}

func isNodeToolName(name string) (tool string, ok bool) {
	if strings.ContainsAny(name, `/\`) {
		base := strings.ToLower(filepath.Base(name))
		base = strings.TrimSuffix(base, ".exe")
		base = strings.TrimSuffix(base, ".wasm")
		switch base {
		case "node":
			return "node", true
		case "npm":
			return "npm", true
		case "npx":
			return "npx", true
		default:
			return "", false
		}
	}
	base := strings.ToLower(name)
	base = strings.TrimSuffix(base, ".exe")
	base = strings.TrimSuffix(base, ".wasm")
	switch base {
	case "node":
		return "node", true
	case "npm":
		return "npm", true
	case "npx":
		return "npx", true
	default:
		return "", false
	}
}

func parseNodeShebang(absPath string) (isNode bool, extraArgs []string) {
	f, err := os.Open(absPath)
	if err != nil {
		return false, nil
	}
	defer f.Close()
	buf := make([]byte, 256)
	n, _ := f.Read(buf)
	if n < 2 || buf[0] != '#' || buf[1] != '!' {
		return false, nil
	}
	line := string(buf[2:n])
	if nl := strings.IndexByte(line, '\n'); nl >= 0 {
		line = line[:nl]
	}
	line = strings.TrimSpace(strings.TrimSuffix(line, "\r"))
	fields := strings.Fields(line)
	if len(fields) == 0 {
		return false, nil
	}
	interpBase := strings.ToLower(filepath.Base(fields[0]))
	if interpBase == "env" && len(fields) >= 2 {
		target := strings.ToLower(fields[1])
		if target == "node" || target == "npm" || target == "npx" {
			return true, fields[2:]
		}
		return false, nil
	}
	if interpBase == "node" {
		return true, fields[1:]
	}
	return false, nil
}

func nodeBuiltinMiddleware(next interp.ExecHandlerFunc) interp.ExecHandlerFunc {
	return func(ctx context.Context, args []string) error {
		if len(args) == 0 {
			return next(ctx, args)
		}
		tool, ok := isNodeToolName(args[0])
		if !ok {
			return next(ctx, args)
		}
		// Allow explicit path to an external node binary if someone insists on running it.
		if strings.ContainsAny(args[0], `/\`) {
			clean := filepath.Clean(args[0])
			if clean != "/.mohabbat/bin/node" && clean != "/usr/bin/node" && clean != "/bin/node" &&
				clean != "/.mohabbat/bin/npm" && clean != "/usr/bin/npm" && clean != "/bin/npm" &&
				clean != "/.mohabbat/bin/npx" && clean != "/usr/bin/npx" && clean != "/bin/npx" {
				if _, err := os.Stat(args[0]); err == nil {
					return next(ctx, args)
				}
			}
		}
		hc := interp.HandlerCtx(ctx)
		code := runNodeToolBuiltin(ctx, hc, tool, args[1:])
		if code != 0 {
			return interp.ExitStatus(uint8(code))
		}
		return nil
	}
}

func parseNodeCLI(args []string) nodeCLIOptions {
	var opts nodeCLIOptions
	endOfOpts := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if !endOfOpts {
			switch arg {
			case "--":
				endOfOpts = true
				continue
			case "-v", "--version":
				opts.showVersion = true
				return opts
			case "-h", "--help":
				opts.showHelp = true
				return opts
			case "-c", "--check":
				opts.checkOnly = true
				opts.execArgv = append(opts.execArgv, arg)
				continue
			case "--input-type=module":
				opts.isModule = true
				opts.execArgv = append(opts.execArgv, arg)
				continue
			case "--input-type":
				opts.execArgv = append(opts.execArgv, arg)
				if i+1 < len(args) {
					i++
					if args[i] == "module" {
						opts.isModule = true
					}
					opts.execArgv = append(opts.execArgv, args[i])
				}
				continue
			case "-r", "--require":
				opts.execArgv = append(opts.execArgv, arg)
				if i+1 < len(args) {
					i++
					opts.preloads = append(opts.preloads, args[i])
					opts.execArgv = append(opts.execArgv, args[i])
				}
				continue
			case "-e", "--eval", "-p", "--print":
				if arg == "-p" || arg == "--print" {
					opts.printResult = true
				}
				opts.hasEval = true
				if i+1 < len(args) {
					i++
					opts.evalCode = args[i]
				}
				if i+1 < len(args) {
					opts.scriptArgs = append([]string(nil), args[i+1:]...)
				}
				return opts
			}
			if strings.HasPrefix(arg, "-") {
				opts.execArgv = append(opts.execArgv, arg)
				continue
			}
		}
		opts.scriptPath = arg
		if i+1 < len(args) {
			opts.scriptArgs = append([]string(nil), args[i+1:]...)
		}
		return opts
	}
	return opts
}

func envMapForNode(hc interp.HandlerContext) map[string]string {
	out := make(map[string]string)
	for _, kv := range os.Environ() {
		if eq := strings.IndexByte(kv, '='); eq > 0 {
			out[kv[:eq]] = kv[eq+1:]
		}
	}
	if hc.Env != nil {
		hc.Env.Each(func(name string, vr expand.Variable) bool {
			if vr.Set {
				out[name] = vr.String()
			}
			return true
		})
	}
	return out
}

func stripShebang(src string) string {
	if strings.HasPrefix(src, "#!") {
		if nl := strings.IndexByte(src, '\n'); nl >= 0 {
			return src[nl:]
		}
		return ""
	}
	return src
}

func runNodeToolBuiltin(ctx context.Context, hc interp.HandlerContext, tool string, args []string) (exitCode int) {
	if tool == "node" && len(args) >= 1 {
		if args[0] == "--mohabbat-npm" {
			tool = "npm"
			args = args[1:]
		} else if args[0] == "--mohabbat-npx" {
			tool = "npx"
			args = args[1:]
		}
	}

	var opts nodeCLIOptions
	if tool == "node" {
		opts = parseNodeCLI(args)
		if opts.showVersion {
			fmt.Fprintln(hc.Stdout, kabibiNodeVersion)
			return 0
		}
		if opts.showHelp {
			fmt.Fprintln(hc.Stdout, "Usage: node [-v|--version] [-e|--eval <code>] [-p|--print <code>] [-r|--require <mod>] [-c|--check] [<script.js> [args...]]")
			return 0
		}
	}

	defer func() {
		if r := recover(); r != nil {
			if sentinel, ok := r.(nodeExitSentinel); ok {
				exitCode = sentinel.code
				return
			}
			panic(r)
		}
	}()

	cwd := hc.Dir
	if cwd == "" {
		if wd, err := os.Getwd(); err == nil {
			cwd = wd
		} else {
			cwd = "/"
		}
	}
	envMap := envMapForNode(hc)

	rt := quickjs.New()
	defer rt.Close()

	loop := stdlib.NewLoop(rt)
	defer loop.Close()

	stopCancel := context.AfterFunc(ctx, func() {
		loop.Close()
	})
	defer stopCancel()

	var stdoutMu, stderrMu sync.Mutex
	safeOut := &syncWriter{w: hc.Stdout, mu: &stdoutMu}
	safeErr := &syncWriter{w: hc.Stderr, mu: &stderrMu}

	var jsArgv []string
	switch tool {
	case "npm", "npx":
		jsArgv = append([]string{tool}, args...)
	default:
		if opts.scriptPath != "" {
			jsArgv = append([]string{"node", opts.scriptPath}, opts.scriptArgs...)
		} else {
			jsArgv = append([]string{"node"}, opts.scriptArgs...)
		}
	}

	exitSet := false
	exitVal := 0

	cfg := stdlib.Config{
		Stdout: safeOut,
		Stderr: safeErr,
		Loop:   loop,
		FS:     &stdlib.FS{Loop: loop},
		Process: &stdlib.Process{
			Args:    jsArgv,
			Env:     envMap,
			Cwd:     cwd,
			Stdout:  safeOut,
			Stderr:  safeErr,
			Stdin:   hc.Stdin,
			Version: kabibiNodeVersion,
			Exit: func(code int) {
				exitSet = true
				exitVal = code
				loop.Close()
				panic(nodeExitSentinel{code: code})
			},
			Unhandled: func(reason quickjs.Value) {
				fmt.Fprintf(safeErr, "UnhandledPromiseRejection: %s\n", reason.String())
				exitSet = true
				exitVal = 1
			},
		},
		OS:           &stdlib.OSInfo{},
		Fetch:        &stdlib.Fetch{Loop: loop},
		DNS:          &stdlib.DNS{Loop: loop},
		Serve:        &stdlib.Serve{Loop: loop},
		Sockets:      &stdlib.WebSockets{Loop: loop},
		Run:          &stdlib.Run{Loop: loop, Allow: func(string, []string) error { return nil }, Dir: cwd, Env: envMap},
		WindowsPaths: runtime.GOOS == "windows",
	}

	if err := stdlib.Install(rt, cfg); err != nil {
		fmt.Fprintf(safeErr, "node bootstrap error: %v\n", err)
		return 1
	}

	// Override cwd/chdir so scripts calling process.chdir() update per-invocation cwd.
	currentCwd := cwd
	if procVal, err := rt.Get("process"); err == nil && procVal.IsObject() {
		_ = procVal.Set("cwd", func() string { return currentCwd })
		_ = procVal.Set("chdir", func(dir string) error {
			target := dir
			if !filepath.IsAbs(target) {
				target = filepath.Join(currentCwd, target)
			}
			info, err := os.Stat(target)
			if err != nil {
				return err
			}
			if !info.IsDir() {
				return fmt.Errorf("ENOTDIR: not a directory '%s'", target)
			}
			currentCwd = filepath.Clean(target)
			return nil
		})
		_ = procVal.Set("execPath", "/.mohabbat/bin/node")
	}

	installKabibiChildProcess(ctx, rt, loop, safeOut, safeErr, &currentCwd, envMap)
	installKabibiCommonJS(rt, &currentCwd)

	runPreloads := func() error {
		for _, mod := range opts.preloads {
			if _, err := rt.Eval(fmt.Sprintf("require(%q);", mod)); err != nil {
				return err
			}
		}
		return nil
	}

	var runErr error
	if tool == "npm" || tool == "npx" {
		_ = rt.Set("__mohabbatNpmMode", tool)
		_ = rt.Set("__mohabbatNpmArgv", args)
		_, runErr = rt.EvalFileContext(ctx, "<npm_cli.js>", embeddedNpmCLIJS)
	} else if opts.hasEval {
		if runErr = runPreloads(); runErr == nil {
			if opts.checkOnly {
				if opts.isModule {
					runErr = rt.CheckModuleSyntax(opts.evalCode)
				} else {
					runErr = rt.CheckSyntax(opts.evalCode)
				}
			} else {
				var v quickjs.Value
				if opts.isModule {
					_, runErr = rt.EvalModuleContext(ctx, "<eval>.mjs", opts.evalCode)
				} else {
					v, runErr = rt.EvalFileContext(ctx, "<eval>", opts.evalCode)
				}
				if runErr == nil && opts.printResult {
					fmt.Fprintln(safeOut, stdlib.Inspect(rt, v))
				}
			}
		}
	} else if opts.scriptPath != "" {
		absPath := opts.scriptPath
		if !filepath.IsAbs(absPath) {
			absPath = filepath.Join(currentCwd, absPath)
		}
		rawBytes, err := os.ReadFile(absPath)
		if err != nil {
			fmt.Fprintf(safeErr, "node: cannot read %s: %v\n", opts.scriptPath, err)
			return 1
		}
		src := stripShebang(string(rawBytes))
		if opts.checkOnly {
			if isKabibiEsmFile(absPath) {
				runErr = rt.CheckModuleSyntax(src)
			} else {
				runErr = rt.CheckSyntax(src)
			}
		} else if runErr = runPreloads(); runErr == nil {
			if isKabibiEsmFile(absPath) {
				_, runErr = rt.EvalModuleContext(ctx, absPath, src)
			} else {
				scriptDir := filepath.Dir(absPath)
				runErr = evalCommonJSFile(ctx, rt, absPath, scriptDir, src)
			}
		}
	} else {
		rawBytes, err := io.ReadAll(hc.Stdin)
		if err != nil {
			fmt.Fprintf(safeErr, "node: stdin read error: %v\n", err)
			return 1
		}
		if len(bytes.TrimSpace(rawBytes)) == 0 {
			return 0
		}
		src := stripShebang(string(rawBytes))
		if runErr = runPreloads(); runErr == nil {
			if opts.isModule {
				_, runErr = rt.EvalModuleContext(ctx, "<stdin>.mjs", src)
			} else {
				_, runErr = rt.EvalFileContext(ctx, "<stdin>", src)
			}
		}
	}

	if runErr == nil && !exitSet {
		if lerr := loop.Run(ctx); lerr != nil && !errors.Is(lerr, context.Canceled) {
			runErr = lerr
		}
	}

	if ctx.Err() != nil {
		return 130
	}
	if exitSet {
		return exitVal
	}
	if runErr != nil {
		fmt.Fprintf(safeErr, "%v\n", runErr)
		return 1
	}
	if procVal, err := rt.Get("process"); err == nil && procVal.IsObject() {
		if ec, err := procVal.Get("exitCode"); err == nil && ec.Kind() == quickjs.KindNumber {
			return ec.Int()
		}
	}
	return 0
}

type syncWriter struct {
	w  io.Writer
	mu *sync.Mutex
}

func (sw *syncWriter) Write(p []byte) (int, error) {
	if sw.w == nil {
		return len(p), nil
	}
	sw.mu.Lock()
	defer sw.mu.Unlock()
	return sw.w.Write(p)
}

func isKabibiEsmFile(absPath string) bool {
	if strings.HasSuffix(absPath, ".mjs") {
		return true
	}
	if strings.HasSuffix(absPath, ".cjs") || strings.HasSuffix(absPath, ".json") {
		return false
	}
	dir := filepath.Dir(absPath)
	for {
		pkgPath := filepath.Join(dir, "package.json")
		if data, err := os.ReadFile(pkgPath); err == nil {
			var pkg struct {
				Type string `json:"type"`
			}
			if json.Unmarshal(data, &pkg) == nil {
				return pkg.Type == "module"
			}
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return false
}

func installKabibiChildProcess(
	parentCtx context.Context,
	rt *quickjs.Runtime,
	loop *stdlib.Loop,
	defaultOut, defaultErr io.Writer,
	currentCwd *string,
	baseEnv map[string]string,
) {
	runInProcess := func(prog string, args []string, dir string, env map[string]string) (stdout, stderr []byte, code int, err error) {
		var outBuf, errBuf bytes.Buffer
		envPairs := make([]string, 0, len(env))
		for k, v := range env {
			envPairs = append(envPairs, k+"="+v)
		}
		if dir == "" {
			dir = *currentCwd
		}
		// Route `sh -c <cmd>` or `cmd.exe /d /s /c <cmd>` directly through mvdan/sh.
		script := ""
		base := strings.ToLower(filepath.Base(prog))
		if (base == "sh" || base == "bash") && len(args) >= 2 && args[0] == "-c" {
			script = args[1]
		} else if base == "cmd.exe" && len(args) >= 2 {
			for i, a := range args {
				if strings.EqualFold(a, "/c") && i+1 < len(args) {
					script = strings.Join(args[i+1:], " ")
					break
				}
			}
		}
		if script == "" {
			parts := make([]string, 0, 1+len(args))
			parts = append(parts, quoteShArg(prog))
			for _, a := range args {
				parts = append(parts, quoteShArg(a))
			}
			script = strings.Join(parts, " ")
		}

		parsed, perr := syntax.NewParser().Parse(strings.NewReader(script), "")
		if perr != nil {
			return nil, []byte(perr.Error() + "\n"), 1, perr
		}
		runner, rerr := createRunnerWithEnv(
			parentCtx,
			strings.NewReader(""),
			&outBuf,
			&errBuf,
			dir,
			expand.ListEnviron(envPairs...),
			nil,
		)
		if rerr != nil {
			return nil, []byte(rerr.Error() + "\n"), 1, rerr
		}
		execErr := runner.Run(parentCtx, parsed)
		if execErr != nil {
			var es interp.ExitStatus
			if errors.As(execErr, &es) {
				return outBuf.Bytes(), errBuf.Bytes(), int(es), nil
			}
			return outBuf.Bytes(), append(errBuf.Bytes(), []byte(execErr.Error()+"\n")...), 1, nil
		}
		return outBuf.Bytes(), errBuf.Bytes(), 0, nil
	}

	readEnv := func(opts quickjs.Value) map[string]string {
		out := make(map[string]string, len(baseEnv))
		for k, v := range baseEnv {
			out[k] = v
		}
		if opts.IsObject() {
			if ev, err := opts.Get("env"); err == nil && ev.IsObject() {
				out = make(map[string]string)
				keys := ev.Keys()
				for _, k := range keys {
					if v, err := ev.Get(k); err == nil && !v.IsUndefined() && !v.IsNull() {
						out[k] = v.String()
					}
				}
			}
		}
		return out
	}
	readDir := func(opts quickjs.Value) string {
		if opts.IsObject() {
			if dv, err := opts.Get("cwd"); err == nil && !dv.IsUndefined() && !dv.IsNull() {
				return dv.String()
			}
		}
		return *currentCwd
	}

	_ = rt.Set("__kabibiSpawnInProc", func(prog string, args []string, opts quickjs.Value) quickjs.Value {
		dir := readDir(opts)
		env := readEnv(opts)
		res := rt.NewObject()
		outP := rt.NewPromise()
		stdoutCh := make(chan []byte, 1)
		_ = stdoutCh
		_ = res.Set("run", func(onOut, onErr, onClose quickjs.Value) {
			loop.Begin()
			go func() {
				defer loop.Done()
				so, se, code, _ := runInProcess(prog, args, dir, env)
				loop.Post(func() {
					if len(so) > 0 && onOut.IsFunction() {
						_, _ = onOut.Call(so)
					}
					if len(se) > 0 && onErr.IsFunction() {
						_, _ = onErr.Call(se)
					}
					if onClose.IsFunction() {
						_, _ = onClose.Call(code)
					}
					outP.Resolve(code)
				})
			}()
		})
		return res
	})
	_ = rt.Set("__kabibiSpawnSyncInProc", func(prog string, args []string, opts quickjs.Value) quickjs.Value {
		dir := readDir(opts)
		env := readEnv(opts)
		so, se, code, err := runInProcess(prog, args, dir, env)
		res := rt.NewObject()
		_ = res.Set("status", code)
		_ = res.Set("stdout", so)
		_ = res.Set("stderr", se)
		if err != nil {
			_ = res.Set("error", rt.NewError("Error", err.Error()))
		}
		return res
	})
	_ = defaultOut
	_ = defaultErr
}

func quoteShArg(s string) string {
	if s == "" {
		return "''"
	}
	safe := true
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
			c == '_' || c == '.' || c == '/' || c == ':' || c == '@' || c == '%' || c == '+' || c == '=' || c == ',' || c == '-' || c == '\\') {
			safe = false
			break
		}
	}
	if safe {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'"
}

const kabibiBootstrapJS = `
(function(global) {
  const cjsCache = Object.create(null);

  function resolveModulePath(spec, fromDir) {
    return global.__kabibiResolveModule(spec, fromDir);
  }

  function makeRequire(fromDir) {
    function require(spec) {
      const bare = spec.startsWith('node:') ? spec.slice(5) : spec;
      if (bare === 'child_process') return cpOverride;
      if (global.__kabibiHasBuiltin(spec)) return global.__kabibiGetBuiltin(spec);
      const filename = resolveModulePath(spec, fromDir);
      if (!filename) {
        const err = new Error("Cannot find module '" + spec + "' from '" + fromDir + "'");
        err.code = 'MODULE_NOT_FOUND';
        throw err;
      }
      if (Object.prototype.hasOwnProperty.call(cjsCache, filename)) {
        return cjsCache[filename].exports;
      }
      const mod = { id: filename, filename, exports: {}, loaded: false };
      cjsCache[filename] = mod;
      let src = global.__kabibiReadFile(filename);
      if (filename.endsWith('.json')) {
        mod.exports = JSON.parse(src);
        mod.loaded = true;
        return mod.exports;
      }
      if (src.startsWith('#!')) {
        const nl = src.indexOf('\n');
        src = nl >= 0 ? src.slice(nl) : '';
      }
      const dirname = global.__kabibiDirname(filename);
      const childReq = makeRequire(dirname);
      const fn = new Function('exports', 'require', 'module', '__filename', '__dirname', src);
      fn(mod.exports, childReq, mod, filename, dirname);
      mod.loaded = true;
      return mod.exports;
    }
    require.cache = cjsCache;
    require.resolve = (spec) => {
      if (global.__kabibiHasBuiltin(spec)) return spec.startsWith('node:') ? spec : 'node:' + spec;
      const hit = resolveModulePath(spec, fromDir);
      if (!hit) {
        const err = new Error("Cannot find module '" + spec + "'");
        err.code = 'MODULE_NOT_FOUND';
        throw err;
      }
      return hit;
    };
    return require;
  }

  const EventEmitter = global.__kabibiGetBuiltin('node:events').EventEmitter;
  function makeDataStream() {
    const ee = new EventEmitter();
    ee._buf = [];
    ee.push = (chunk) => {
      if (chunk === null) ee.emit('end');
      else ee.emit('data', Buffer.from(chunk));
    };
    return ee;
  }

  const cpOverride = {
    spawn(cmd, args, opts) {
      if (args && !Array.isArray(args)) { opts = args; args = []; }
      args = Array.isArray(args) ? args.map(String) : [];
      opts = opts || {};
      const child = new EventEmitter();
      child.stdout = makeDataStream();
      child.stderr = makeDataStream();
      child.stdin = null;
      child.exitCode = null;
      const handle = global.__kabibiSpawnInProc(String(cmd), args, opts);
      handle.run(
        (b) => child.stdout.push(b),
        (b) => child.stderr.push(b),
        (code) => {
          child.exitCode = code;
          child.stdout.push(null);
          child.stderr.push(null);
          child.emit('exit', code, null);
          child.emit('close', code, null);
        }
      );
      return child;
    },
    spawnSync(cmd, args, opts) {
      if (args && !Array.isArray(args)) { opts = args; args = []; }
      args = Array.isArray(args) ? args.map(String) : [];
      opts = opts || {};
      const res = global.__kabibiSpawnSyncInProc(String(cmd), args, opts);
      const enc = opts.encoding;
      const out = Buffer.from(res.stdout || []);
      const err = Buffer.from(res.stderr || []);
      return {
        status: res.status,
        stdout: enc && enc !== 'buffer' ? out.toString(enc) : out,
        stderr: enc && enc !== 'buffer' ? err.toString(enc) : err,
        error: res.error,
      };
    },
    execFile(file, args, opts, cb) {
      if (typeof args === 'function') { cb = args; args = []; opts = {}; }
      else if (typeof opts === 'function') { cb = opts; if (!Array.isArray(args)) { opts = args; args = []; } else { opts = {}; } }
      const child = cpOverride.spawn(file, args || [], opts || {});
      const outs = [], errs = [];
      child.stdout.on('data', (c) => outs.push(c));
      child.stderr.on('data', (c) => errs.push(c));
      child.on('close', (code) => {
        if (!cb) return;
        const so = Buffer.concat(outs).toString('utf8');
        const se = Buffer.concat(errs).toString('utf8');
        if (code !== 0) { const e = new Error('Command failed: ' + file); e.code = code; cb(e, so, se); }
        else cb(null, so, se);
      });
      return child;
    },
    exec(command, opts, cb) {
      if (typeof opts === 'function') { cb = opts; opts = {}; }
      return cpOverride.execFile('sh', ['-c', String(command)], opts || {}, cb);
    },
    execFileSync(file, args, opts) {
      if (args && !Array.isArray(args)) { opts = args; args = []; }
      const res = cpOverride.spawnSync(file, args || [], opts || {});
      if (res.error) throw res.error;
      if (res.status !== 0) { const e = new Error('Command failed: ' + file); e.status = res.status; throw e; }
      return res.stdout;
    },
    execSync(command, opts) {
      return cpOverride.execFileSync('sh', ['-c', String(command)], opts || {});
    },
  };

  global.require = makeRequire(global.process.cwd());
  global.__kabibiMakeRequire = makeRequire;
})(globalThis);
`

func installKabibiCommonJS(rt *quickjs.Runtime, currentCwd *string) {
	builtins := []string{
		"fs", "fs/promises", "path", "path/posix", "path/win32",
		"events", "util", "assert", "assert/strict", "buffer",
		"crypto", "zlib", "stream", "stream/web", "stream/promises",
		"url", "querystring", "string_decoder", "vm", "os",
		"process", "http", "https", "dns", "dns/promises",
		"timers", "timers/promises", "child_process", "worker_threads",
	}
	builtinSet := make(map[string]bool, len(builtins))
	for _, b := range builtins {
		builtinSet[b] = true
	}
	builtinCache := make(map[string]quickjs.Value)

	_ = rt.Set("__kabibiHasBuiltin", func(spec string) bool {
		bare := strings.TrimPrefix(spec, "node:")
		return builtinSet[bare]
	})
	_ = rt.Set("__kabibiGetBuiltin", func(spec string) (quickjs.Value, error) {
		bare := strings.TrimPrefix(spec, "node:")
		if v, ok := builtinCache[bare]; ok {
			return v, nil
		}
		ns, err := rt.RequireModule("node:"+bare, "")
		if err != nil {
			ns, err = rt.RequireModule(bare, "")
		}
		if err != nil {
			return quickjs.Value{}, err
		}
		val := ns
		if d, derr := ns.Get("default"); derr == nil && !d.IsUndefined() {
			val = d
		}
		builtinCache[bare] = val
		return val, nil
	})
	_ = rt.Set("__kabibiReadFile", func(p string) (string, error) {
		b, err := os.ReadFile(p)
		if err != nil {
			return "", err
		}
		return string(b), nil
	})
	_ = rt.Set("__kabibiDirname", func(p string) string {
		return filepath.Dir(p)
	})
	_ = rt.Set("__kabibiResolveModule", func(spec, fromDir string) string {
		if fromDir == "" {
			fromDir = *currentCwd
		}
		return resolveNodeModuleFile(spec, fromDir)
	})
	_, _ = rt.EvalFileContext(context.Background(), "<kabibi-cjs>", kabibiBootstrapJS)
}

func evalCommonJSFile(ctx context.Context, rt *quickjs.Runtime, filename, dirname, src string) error {
	_ = rt.Set("__kabibiEntryFile", filename)
	_ = rt.Set("__kabibiEntryDir", dirname)
	_ = rt.Set("__kabibiEntrySrc", src)
	_, err := rt.EvalFileContext(ctx, filename, `(function(){
		const mod = { id: globalThis.__kabibiEntryFile, filename: globalThis.__kabibiEntryFile, exports: {}, loaded: false };
		const req = globalThis.__kabibiMakeRequire(globalThis.__kabibiEntryDir);
		const fn = new Function('exports', 'require', 'module', '__filename', '__dirname', globalThis.__kabibiEntrySrc);
		fn(mod.exports, req, mod, globalThis.__kabibiEntryFile, globalThis.__kabibiEntryDir);
		mod.loaded = true;
	})();`)
	return err
}

func resolveNodeModuleFile(spec, fromDir string) string {
	tryFile := func(p string) string {
		if info, err := os.Stat(p); err == nil && !info.IsDir() {
			return p
		}
		return ""
	}
	resolveFileOrDir := func(base string) string {
		for _, ext := range []string{"", ".js", ".cjs", ".json"} {
			if hit := tryFile(base + ext); hit != "" {
				return hit
			}
		}
		if data, err := os.ReadFile(filepath.Join(base, "package.json")); err == nil {
			var pkg struct {
				Main string `json:"main"`
			}
			if json.Unmarshal(data, &pkg) == nil && pkg.Main != "" {
				target := filepath.Join(base, pkg.Main)
				for _, ext := range []string{"", ".js", ".cjs", ".json", "/index.js"} {
					if hit := tryFile(target + ext); hit != "" {
						return hit
					}
				}
			}
		}
		for _, idx := range []string{"index.js", "index.cjs", "index.json"} {
			if hit := tryFile(filepath.Join(base, idx)); hit != "" {
				return hit
			}
		}
		return ""
	}
	if strings.HasPrefix(spec, "./") || strings.HasPrefix(spec, "../") || filepath.IsAbs(spec) {
		target := spec
		if !filepath.IsAbs(target) {
			target = filepath.Join(fromDir, target)
		}
		return resolveFileOrDir(target)
	}
	dir := filepath.Clean(fromDir)
	for {
		if hit := resolveFileOrDir(filepath.Join(dir, "node_modules", spec)); hit != "" {
			return hit
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return ""
}
