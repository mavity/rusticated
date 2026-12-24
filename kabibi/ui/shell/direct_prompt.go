package shell

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"mvdan.cc/sh/v3/interp"
	"mvdan.cc/sh/v3/syntax"
)

// DirectFileOpRequest describes a direct-prompt cp, mv, or rm invocation.
type DirectFileOpRequest struct {
	Kind         string // "cp", "mv", or "rm"
	Sources      []string
	Dest         string
	Force        bool
	SkipExisting bool
	Recursive    bool
}

// DirectPromptHooks connects direct-prompt shell builtins (cp, mv, rm, mkdir, edit)
// to the interactive TUI host without coupling shell to app/dialog packages.
type DirectPromptHooks struct {
	PromptIncomplete      func(ctx context.Context, cmd string, args []string) error
	RunFileOp             func(ctx context.Context, op DirectFileOpRequest) error
	RefreshPanels         func()
	OpenEditor            func(ctx context.Context, path string) error
	OpenEditorWithOptions func(ctx context.Context, path string, diffMode *bool, diffPath string) error
}

type directPromptContextKey struct{}

type directPromptState struct {
	rawArgCount int
	hooks       *DirectPromptHooks
}

func withDirectPrompt(ctx context.Context, rawArgCount int, hooks *DirectPromptHooks) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, directPromptContextKey{}, directPromptState{
		rawArgCount: rawArgCount,
		hooks:       hooks,
	})
}

func withoutDirectPrompt(ctx context.Context) context.Context {
	if ctx == nil {
		return context.Background()
	}
	return context.WithValue(ctx, directPromptContextKey{}, nil)
}

func directPromptFromContext(ctx context.Context) (directPromptState, bool) {
	if ctx == nil {
		return directPromptState{}, false
	}
	st, ok := ctx.Value(directPromptContextKey{}).(directPromptState)
	if !ok || st.hooks == nil {
		return directPromptState{}, false
	}
	return st, true
}

// isDirectTopLevelCall reports whether file is a single unredirected,
// non-backgrounded, non-negated CallExpr without leading assignments.
func isDirectTopLevelCall(file *syntax.File) (rawArgCount int, ok bool) {
	if file == nil || len(file.Stmts) != 1 {
		return 0, false
	}
	stmt := file.Stmts[0]
	if stmt == nil || stmt.Background || stmt.Negated || len(stmt.Redirs) != 0 {
		return 0, false
	}
	call, isCall := stmt.Cmd.(*syntax.CallExpr)
	if !isCall || len(call.Assigns) != 0 || len(call.Args) == 0 {
		return 0, false
	}
	return len(call.Args) - 1, true
}

// isDirectPanelExemptCommand reports whether parsed is a direct top-level
// invocation of cp, mv, rm, mkdir, or edit, which should keep blue panels visible.
func isDirectPanelExemptCommand(file *syntax.File) bool {
	if _, ok := isDirectTopLevelCall(file); !ok {
		return false
	}
	call := file.Stmts[0].Cmd.(*syntax.CallExpr)
	switch call.Args[0].Lit() {
	case "cp", "mv", "rm", "mkdir", "edit":
		return true
	}
	return false
}

func parseDiffBool(raw string) (bool, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "true", "on", "1", "yes":
		return true, true
	case "false", "off", "0", "no":
		return false, true
	default:
		return false, false
	}
}

func parseEditArgs(args []string) (files []string, diffMode *bool, diffPath string, err error) {
	endOfFlags := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if !endOfFlags && arg == "--" {
			endOfFlags = true
			continue
		}
		if !endOfFlags && arg == "--diff" {
			val := true
			if i+1 < len(args) && args[i+1] != "--" {
				if parsed, ok := parseDiffBool(args[i+1]); ok {
					val = parsed
					diffPath = ""
					i++
				} else if len(files) > 0 && !strings.HasPrefix(args[i+1], "-") {
					diffPath = args[i+1]
					i++
				}
			}
			v := val
			diffMode = &v
			continue
		}
		if !endOfFlags && strings.HasPrefix(arg, "--diff=") {
			rawVal := strings.TrimPrefix(arg, "--diff=")
			if parsed, ok := parseDiffBool(rawVal); ok {
				v := parsed
				diffMode = &v
				diffPath = ""
			} else if rawVal == "" {
				return nil, nil, "", fmt.Errorf("invalid empty --diff= value")
			} else {
				v := true
				diffMode = &v
				diffPath = rawVal
			}
			continue
		}
		files = append(files, arg)
	}
	return files, diffMode, diffPath, nil
}

func editBuiltinMiddleware(next interp.ExecHandlerFunc) interp.ExecHandlerFunc {
	return func(ctx context.Context, args []string) error {
		if len(args) == 0 || args[0] != "edit" {
			return next(ctx, args)
		}
		hc := interp.HandlerCtx(ctx)
		session, _ := execSessionFromContext(ctx)
		var hooks *DirectPromptHooks
		if session != nil {
			hooks = session.DirectPromptHooks()
		}

		files, diffMode, diffPath, parseErr := parseEditArgs(args[1:])
		if parseErr != nil {
			fmt.Fprintf(hc.Stderr, "edit: %v\n", parseErr)
			return interp.ExitStatus(1)
		}

		if len(files) == 0 {
			if diffMode == nil && diffPath == "" {
				if dp, ok := directPromptFromContext(ctx); ok && dp.rawArgCount == 0 && dp.hooks.PromptIncomplete != nil {
					if err := dp.hooks.PromptIncomplete(ctx, "edit", nil); err != nil {
						fmt.Fprintf(hc.Stderr, "edit: %v\n", err)
						return interp.ExitStatus(1)
					}
					return nil
				}
			}
			fmt.Fprintln(hc.Stderr, "edit: missing file operand")
			return interp.ExitStatus(1)
		}

		if hooks == nil || (hooks.OpenEditorWithOptions == nil && hooks.OpenEditor == nil) {
			fmt.Fprintln(hc.Stderr, "edit: interactive terminal required")
			return interp.ExitStatus(1)
		}

		resolvedDiffPath := ""
		if diffPath != "" {
			resolvedDiffPath = diffPath
			if !filepath.IsAbs(resolvedDiffPath) {
				resolvedDiffPath = filepath.Join(hc.Dir, resolvedDiffPath)
			}
			resolvedDiffPath = filepath.Clean(resolvedDiffPath)
		}

		for _, raw := range files {
			path := raw
			if !filepath.IsAbs(path) {
				path = filepath.Join(hc.Dir, path)
			}
			path = filepath.Clean(path)
			var err error
			if hooks.OpenEditorWithOptions != nil {
				err = hooks.OpenEditorWithOptions(ctx, path, diffMode, resolvedDiffPath)
			} else {
				err = hooks.OpenEditor(ctx, path)
			}
			if err != nil {
				fmt.Fprintf(hc.Stderr, "edit: %v\n", err)
				return interp.ExitStatus(1)
			}
		}
		return nil
	}
}

type parsedFileOpFlags struct {
	positional []string
	force      bool
	skip       bool
	recursive  bool
	help       bool
	exotic     bool
}

func parseSimpleFileOpArgs(cmd string, args []string) parsedFileOpFlags {
	var res parsedFileOpFlags
	endOfFlags := false
	for _, arg := range args {
		if !endOfFlags && arg == "--" {
			endOfFlags = true
			continue
		}
		if !endOfFlags && strings.HasPrefix(arg, "--") {
			switch arg {
			case "--help":
				res.help = true
			case "--force":
				if cmd == "cp" || cmd == "mv" || cmd == "rm" {
					res.force = true
					res.skip = false
				} else {
					res.exotic = true
				}
			case "--no-clobber":
				if cmd == "cp" || cmd == "mv" {
					res.skip = true
					res.force = false
				} else {
					res.exotic = true
				}
			case "--interactive":
				if cmd == "cp" || cmd == "mv" || cmd == "rm" {
					res.force = false
					res.skip = false
				} else {
					res.exotic = true
				}
			case "--recursive":
				if cmd == "cp" || cmd == "rm" {
					res.recursive = true
				} else {
					res.exotic = true
				}
			case "--archive":
				if cmd == "cp" {
					res.recursive = true
				} else {
					res.exotic = true
				}
			default:
				res.exotic = true
			}
			continue
		}
		if !endOfFlags && strings.HasPrefix(arg, "-") && len(arg) > 1 {
			for _, ch := range arg[1:] {
				switch ch {
				case 'h':
					res.help = true
				case 'f':
					if cmd == "cp" || cmd == "mv" || cmd == "rm" {
						res.force = true
						res.skip = false
					} else {
						res.exotic = true
					}
				case 'n':
					if cmd == "cp" || cmd == "mv" {
						res.skip = true
						res.force = false
					} else {
						res.exotic = true
					}
				case 'i':
					if cmd == "cp" || cmd == "mv" || cmd == "rm" {
						res.force = false
						res.skip = false
					} else {
						res.exotic = true
					}
				case 'r', 'R':
					if cmd == "cp" || cmd == "rm" {
						res.recursive = true
					} else {
						res.exotic = true
					}
				case 'a':
					if cmd == "cp" {
						res.recursive = true
					} else {
						res.exotic = true
					}
				default:
					res.exotic = true
				}
			}
			continue
		}
		res.positional = append(res.positional, arg)
	}
	return res
}

func resolveShellArgs(dir string, raw []string) []string {
	out := make([]string, len(raw))
	for i, p := range raw {
		if !filepath.IsAbs(p) {
			p = filepath.Join(dir, p)
		}
		out[i] = filepath.Clean(p)
	}
	return out
}

// tryDirectPromptURoot handles direct-prompt cp, mv, rm, and mkdir invocations.
// When handled is false, the caller should fall through to standard u-root execution.
func tryDirectPromptURoot(ctx context.Context, hc interp.HandlerContext, cmd string, args []string) (handled bool, err error) {
	switch cmd {
	case "cp", "mv", "rm", "mkdir":
	default:
		return false, nil
	}

	dp, ok := directPromptFromContext(ctx)
	if !ok {
		return false, nil
	}

	parsed := parseSimpleFileOpArgs(cmd, args)
	if parsed.help {
		return false, nil
	}

	switch cmd {
	case "mkdir":
		if len(parsed.positional) == 0 && dp.rawArgCount == 0 && !parsed.exotic && dp.hooks.PromptIncomplete != nil {
			if err := dp.hooks.PromptIncomplete(ctx, "mkdir", nil); err != nil {
				fmt.Fprintf(hc.Stderr, "mkdir: %v\n", err)
				return true, interp.ExitStatus(1)
			}
			return true, nil
		}
		return false, nil

	case "rm":
		if len(parsed.positional) == 0 && dp.rawArgCount == 0 && !parsed.exotic && dp.hooks.PromptIncomplete != nil {
			if err := dp.hooks.PromptIncomplete(ctx, "rm", nil); err != nil {
				fmt.Fprintf(hc.Stderr, "rm: %v\n", err)
				return true, interp.ExitStatus(1)
			}
			return true, nil
		}
		if parsed.exotic || len(parsed.positional) == 0 || dp.hooks.RunFileOp == nil {
			return false, nil
		}
		sources := resolveShellArgs(hc.Dir, parsed.positional)
		if parsed.force {
			existing := sources[:0]
			for _, src := range sources {
				if _, statErr := os.Lstat(src); statErr == nil {
					existing = append(existing, src)
				}
			}
			sources = existing
			if len(sources) == 0 {
				return true, nil
			}
		}
		if !parsed.recursive {
			for _, src := range sources {
				if info, statErr := os.Lstat(src); statErr == nil && info.IsDir() {
					// Preserve standard rm safety: refuse directories without -r/-R.
					return false, nil
				}
			}
		}
		if err := dp.hooks.RunFileOp(ctx, DirectFileOpRequest{
			Kind:      "rm",
			Sources:   sources,
			Force:     parsed.force,
			Recursive: parsed.recursive,
		}); err != nil {
			fmt.Fprintf(hc.Stderr, "rm: %v\n", err)
			return true, interp.ExitStatus(1)
		}
		return true, nil

	case "cp", "mv":
		if len(parsed.positional) < 2 && !parsed.exotic && dp.hooks.PromptIncomplete != nil {
			if len(parsed.positional) == 0 && dp.rawArgCount != 0 {
				return false, nil
			}
			if err := dp.hooks.PromptIncomplete(ctx, cmd, parsed.positional); err != nil {
				fmt.Fprintf(hc.Stderr, "%s: %v\n", cmd, err)
				return true, interp.ExitStatus(1)
			}
			return true, nil
		}
		if parsed.exotic || len(parsed.positional) < 2 || dp.hooks.RunFileOp == nil {
			return false, nil
		}
		resolved := resolveShellArgs(hc.Dir, parsed.positional)
		sources := resolved[:len(resolved)-1]
		dest := resolved[len(resolved)-1]
		if cmd == "cp" && !parsed.recursive {
			for _, src := range sources {
				if info, statErr := os.Lstat(src); statErr == nil && info.IsDir() {
					// Preserve standard cp safety: let u-root report omitting directory without -r/-R.
					return false, nil
				}
			}
		}
		if err := dp.hooks.RunFileOp(ctx, DirectFileOpRequest{
			Kind:         cmd,
			Sources:      sources,
			Dest:         dest,
			Force:        parsed.force,
			SkipExisting: parsed.skip,
			Recursive:    parsed.recursive,
		}); err != nil {
			fmt.Fprintf(hc.Stderr, "%s: %v\n", cmd, err)
			return true, interp.ExitStatus(1)
		}
		return true, nil
	}

	return false, nil
}
