package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"strings"

	"ai"
	"github.com/charmbracelet/x/term"
	"github.com/mavity/rusticated/kabibi/mount"
	"github.com/mavity/rusticated/kabibi/ui/app"
	"github.com/mavity/rusticated/kabibi/ui/shell"
	"github.com/mavity/rusticated/kabibi/update"
	"github.com/spf13/pflag"
)

type cliOptions struct {
	command    string
	prompt     string
	edit       string
	mounts     []string
	verbose     bool
	help        bool
	version     bool
	checkUpdate bool
	doUpdate    bool
	forceUpdate bool
	disableAI   bool
	toolServer  bool

	positional []string
	aiPrompt   string
	aiFallback bool
}

const cliHelp = `Kabibi - terminal shell and developer assistant

Usage:
  kabibi [flags]
  kabibi help
  kabibi edit <file>
  kabibi ai <tool> [--option value ...]
  kabibi <prompt words...>

Flags:
  -c, --command string   Execute a command or AI prompt in batch mode and exit
  -p, --prompt string    Execute a prompt in one-shot mode and exit
      --edit string      Open a file in the editor, save on exit, and close Kabibi
      --mount string     Mount a toolchain, archive, URL, or Git repo (WASM vegetable only, repeatable)
      --disable-ai       Disable Kabibi AI behavior in this shell process
      --vscode-tool-server  Run the VS Code terminal-tool protocol over stdio
  -v, --verbose          Verbose diagnostics (includes prompts and tool I/O; find-files progress goes to stderr)
  -h, --help             Show this help
      --version          Show the Kabibi version
      --check-update     Check whether a newer Kabibi is available on kabi.bi
      --update           Check for a newer Kabibi, update if available, then launch
      --force-update     Download and replace Kabibi even if versions match, then launch

A single positional file path runs that file as a shell script. Other positional
arguments are joined with spaces and sent directly to the AI as a one-shot prompt.
For that prompt, Kabibi also includes this help text in the system context.

With no command-line input, Kabibi starts its TUI when stdin is a terminal.
When stdin is redirected, it reads shell commands and AI prompts incrementally
from stdin; an incomplete shell construct continues across lines.
`

func printCLIHelp(w io.Writer) {
	_, _ = io.WriteString(w, cliHelp)
}

func parseCLI(args []string, helpOut io.Writer) (cliOptions, error) {
	var opts cliOptions
	if len(args) == 1 && args[0] == "help" {
		opts.help = true
		printCLIHelp(helpOut)
		return opts, nil
	}

	fs := pflag.NewFlagSet("kabibi", pflag.ContinueOnError)
	fs.SetOutput(io.Discard)
	fs.Usage = func() { printCLIHelp(helpOut) }
	fs.StringVarP(&opts.command, "command", "c", "", "Execute a command or AI prompt in batch mode and exit")
	fs.StringVarP(&opts.prompt, "prompt", "p", "", "Execute a prompt in one-shot mode and exit")
	fs.StringVar(&opts.edit, "edit", "", "Open a file in the editor, save on exit, and close Kabibi")
	fs.StringArrayVar(&opts.mounts, "mount", nil, "Mount a toolchain, archive, URL, or Git repo (WASM vegetable only)")
	fs.BoolVarP(&opts.verbose, "verbose", "v", false, "Verbose diagnostics, including prompts and tool I/O; find-files progress goes to stderr")
	fs.BoolVar(&opts.version, "version", false, "Show the Kabibi version")
	fs.BoolVar(&opts.checkUpdate, "check-update", false, "Check whether a newer Kabibi is available on kabi.bi")
	fs.BoolVar(&opts.doUpdate, "update", false, "Download and replace Kabibi if a newer version is available")
	fs.BoolVar(&opts.forceUpdate, "force-update", false, "Download and replace Kabibi even if versions match")
	fs.BoolVar(&opts.disableAI, "disable-ai", false, "Disable Kabibi AI behavior in this shell process")
	fs.BoolVar(&opts.toolServer, "vscode-tool-server", false, "Run the VS Code terminal-tool protocol over stdio")

	if err := fs.Parse(args); err != nil {
		if errors.Is(err, pflag.ErrHelp) {
			opts.help = true
			return opts, nil
		}
		opts.aiPrompt = strings.Join(args, " ")
		opts.aiFallback = true
		return opts, nil
	}

	opts.positional = fs.Args()
	if opts.edit == "" && len(opts.positional) == 2 && opts.positional[0] == "edit" {
		opts.edit = opts.positional[1]
		opts.positional = nil
	}
	if opts.edit == "" && len(opts.positional) == 1 && opts.positional[0] == "help" {
		opts.help = true
		printCLIHelp(helpOut)
	}
	if opts.command == "" && opts.prompt == "" && opts.edit == "" && !opts.help && len(opts.positional) > 1 {
		opts.aiPrompt = strings.Join(opts.positional, " ")
		opts.aiFallback = true
	}
	return opts, nil
}

func main() {
	verbose := os.Getenv("MOHABBAT_VERBOSE") == "1"
	for _, arg := range os.Args[1:] {
		if arg == "-v" || arg == "--verbose" {
			verbose = true
		}
	}
	if verbose {
		fmt.Fprintf(os.Stderr, "[kabibi] main entry: argc=%d\n", len(os.Args))
		for i, arg := range os.Args[1:] {
			if strings.HasPrefix(arg, "-") {
				fmt.Fprintf(os.Stderr, "[kabibi] argv[%d]=%q\n", i+1, arg)
			} else {
				fmt.Fprintf(os.Stderr, "[kabibi] argv[%d]=<redacted value, %d bytes>\n", i+1, len(arg))
			}
		}
	}
	os.Exit(runCLI(os.Args[1:], os.Stdout, os.Stderr, verbose))
}

func runCLI(args []string, stdout, stderr io.Writer, verbose bool) int {
	verbose = verbose || os.Getenv("MOHABBAT_VERBOSE") == "1"
	for _, arg := range args {
		if arg == "-v" || arg == "--verbose" {
			verbose = true
			break
		}
	}
	ai.Verbose = verbose
	if verbose {
		fmt.Fprintf(stderr, "[kabibi] CLI parse begin: argc=%d\n", len(args))
	}
	if name, toolArgs, ok := cliAIToolInvocation(args); ok {
		if err := shell.ExecuteOneShotAITool(context.Background(), name, toolArgs, stdout, verbose); err != nil {
			fmt.Fprintf(stderr, "kabibi: %v\n", err)
			return 1
		}
		return 0
	}
	opts, err := parseCLI(args, stdout)
	if err != nil {
		if verbose {
			fmt.Fprintf(stderr, "[kabibi] CLI parse failed: %v\n", err)
		}
		fmt.Fprintf(stderr, "kabibi: %v\n", err)
		return 2
	}
	verbose = verbose || opts.verbose || os.Getenv("MOHABBAT_VERBOSE") == "1"
	ai.Verbose = verbose
	if opts.version {
		fmt.Fprintf(stdout, "Kabibi %s\n", shell.Version())
		return 0
	}
	// Clean up any leftover .old backup from a prior Windows self-update.
	if len(os.Args) > 0 && os.Args[0] != "" {
		if target, err := update.ResolveTargetPath(os.Args[0]); err == nil {
			update.CleanupOldBinary(target)
		}
	}
	if opts.checkUpdate || opts.doUpdate || opts.forceUpdate {
		updated, target, code := runSelfUpdateCLI(opts, stdout, stderr)
		if code != 0 || (opts.checkUpdate && !opts.doUpdate && !opts.forceUpdate) {
			return code
		}
		if updated && target != "" {
			return runUpdatedBinary(target, stripUpdateFlags(args), stdout, stderr)
		}
	}
	if len(opts.mounts) > 0 {
		mgr := mount.NewManager("", nil)
		if err := mgr.MountSpecs(opts.mounts); err != nil {
			fmt.Fprintf(stderr, "kabibi: --mount: %v\n", err)
			return 2
		}
		defer mgr.Close()
		baseEnv := map[string]string{"PATH": os.Getenv("PATH")}
		for k, v := range mount.MergeMountEnv(baseEnv, mgr.Specs(), os.PathListSeparator) {
			if k == "PATH" || os.Getenv(k) == "" {
				_ = os.Setenv(k, v)
			}
		}
	}
	if opts.toolServer {
		if err := shell.RunVSCodeToolServer(context.Background(), os.Stdin, stdout, ""); err != nil {
			fmt.Fprintf(stderr, "kabibi: VS Code tool server: %v\n", err)
			return 1
		}
		return 0
	}
	mode := "interactive"
	switch {
	case opts.help:
		mode = "help"
	case opts.edit != "":
		mode = "edit"
	case opts.command != "":
		mode = "command"
	case opts.prompt != "":
		mode = "prompt"
	case opts.aiFallback || len(opts.positional) == 1:
		mode = "one-shot"
	}
	if verbose {
		fmt.Fprintf(stderr, "[kabibi] CLI parsed: mode=%s verbose=%t positional_count=%d\n", mode, opts.verbose, len(opts.positional))
	}
	if opts.help {
		return 0
	}

	if opts.edit != "" {
		if verbose {
			fmt.Fprintln(stderr, "[kabibi] booting app for editor mode")
		}
		appWidget, host, err := app.BootWithOptions(verbose, opts.disableAI)
		if err != nil {
			if verbose {
				fmt.Fprintf(stderr, "[kabibi] editor app boot failed: %v\n", err)
			}
			fmt.Fprintf(stderr, "kabibi boot error: %v\n", err)
			return 1
		}
		defer appWidget.Close()
		appWidget.SetExitHandler(func() { host.Stop() })
		if err := appWidget.OpenEditor(opts.edit, true); err != nil {
			if verbose {
				fmt.Fprintf(stderr, "[kabibi] opening editor failed: %v\n", err)
			}
			fmt.Fprintf(stderr, "kabibi: %v\n", err)
			return 1
		}
		if err := host.Run(); err != nil {
			if verbose {
				fmt.Fprintf(stderr, "[kabibi] editor host run failed: %v\n", err)
			}
			fmt.Fprintf(stderr, "kabibi run error: %v\n", err)
			return 1
		}
		return 0
	}

	oneShotInput := opts.command
	if oneShotInput == "" {
		oneShotInput = opts.prompt
	}
	if oneShotInput != "" {
		if opts.disableAI {
			return runOneShotShellLine(oneShotInput, stdout, stderr)
		}
		return runOneShotLine(oneShotInput, opts.verbose, stdout, stderr)
	}

	if opts.aiFallback {
		if opts.disableAI {
			fmt.Fprintln(stderr, "kabibi: AI is unavailable in this shell")
			return 2
		}
		return runOneShotAIPrompt(opts.aiPrompt, opts.verbose, stdout, stderr)
	}

	if len(opts.positional) == 1 {
		info, err := os.Stat(opts.positional[0])
		if err == nil && !info.IsDir() {
			data, readErr := os.ReadFile(opts.positional[0])
			if readErr != nil {
				fmt.Fprintf(stderr, "kabibi: %v\n", readErr)
				return 1
			}
			if opts.disableAI {
				return runOneShotShellLine(string(data), stdout, stderr)
			}
			return runOneShotLine(string(data), opts.verbose, stdout, stderr)
		}
		if opts.disableAI {
			fmt.Fprintln(stderr, "kabibi: AI is unavailable in this shell")
			return 2
		}
		return runOneShotAIPrompt(strings.Join(opts.positional, " "), opts.verbose, stdout, stderr)
	}

	if !term.IsTerminal(os.Stdin.Fd()) {
		opts.verbose = verbose
		return runPipedSession(os.Stdin, stdout, stderr, opts)
	}

	appWidget, host, err := app.BootWithOptions(verbose, opts.disableAI)
	if err != nil {
		if verbose {
			fmt.Fprintf(stderr, "[kabibi] interactive app boot failed: %v\n", err)
		}
		log.Printf("kabibi boot error: %v", err)
		return 1
	}
	if verbose {
		fmt.Fprintln(stderr, "[kabibi] interactive app boot succeeded; entering host.Run")
	}
	defer appWidget.Close()

	if err := host.Run(); err != nil {
		if verbose {
			fmt.Fprintf(stderr, "[kabibi] interactive host.Run failed: %v\n", err)
		}
		log.Printf("kabibi run error: %v", err)
		return 1
	}
	if verbose {
		fmt.Fprintln(stderr, "[kabibi] interactive host.Run returned normally")
	}
	return 0
}

func cliAIToolInvocation(args []string) (name string, toolArgs []string, ok bool) {
	for _, arg := range args {
		if arg == "--disable-ai" {
			return "", nil, false
		}
	}
	i := 0
	for i < len(args) && (args[i] == "-v" || args[i] == "--verbose") {
		i++
	}
	if i+1 >= len(args) || args[i] != "ai" || !shell.IsAIToolName(args[i+1]) {
		return "", nil, false
	}
	return args[i+1], args[i+2:], true
}

func runOneShotShellLine(line string, stdout, stderr io.Writer) int {
	es, err := shell.NewExecutionSession("")
	if err != nil {
		fmt.Fprintf(stderr, "kabibi: session init: %v\n", err)
		return 1
	}
	defer es.Close()
	es.SetAIEnabled(false)

	route, parsed := es.ClassifyInput(line)
	switch route {
	case shell.RouteEmpty, shell.RouteBuiltin:
		return 0
	case shell.RouteIncomplete:
		fmt.Fprintln(stderr, "kabibi: incomplete shell input")
		return 2
	case shell.RouteShell:
		rec, runErr := es.RunCommand(context.Background(), line, parsed, shell.SourceUserShell, func(chunk []byte) {
			if _, writeErr := stdout.Write(chunk); writeErr != nil {
				err = writeErr
			}
		})
		if err != nil {
			fmt.Fprintf(stderr, "kabibi: writing stdout: %v\n", err)
			return 1
		}
		if errors.Is(runErr, shell.ErrUnknownCommandAtStart) {
			fmt.Fprintf(stderr, "%q: executable file not found in $PATH\n", strings.TrimSpace(line))
			return 127
		}
		if runErr != nil {
			fmt.Fprintf(stderr, "kabibi: %v\n", runErr)
			if rec.ExitCode != 0 {
				return rec.ExitCode
			}
			return 1
		}
		return rec.ExitCode
	default:
		fmt.Fprintln(stderr, "kabibi: AI is unavailable in this shell")
		return 2
	}
}

func runOneShotAIPrompt(prompt string, verbose bool, stdout, stderr io.Writer) int {
	exitCode, err := shell.ExecuteOneShotPrompt(
		context.Background(),
		prompt,
		cliHelp,
		verbose,
		stdout,
	)
	if err != nil {
		fmt.Fprintf(stderr, "kabibi: %v\n", err)
		if exitCode == 0 {
			return 1
		}
	}
	return exitCode
}

func runOneShotLine(line string, verbose bool, stdout, stderr io.Writer) int {
	exitCode, err := shell.ExecuteOneShotLine(context.Background(), line, verbose, stdout)
	if err != nil {
		if exitCode == 0 {
			exitCode = 1
		}
		fmt.Fprintf(stderr, "kabibi: %v\n", err)
	}
	return exitCode
}

func stripUpdateFlags(args []string) []string {
	out := make([]string, 0, len(args))
	for _, a := range args {
		if a == "--update" || a == "--force-update" || a == "--check-update" {
			continue
		}
		out = append(out, a)
	}
	return out
}

func runUpdatedBinary(target string, args []string, stdout, stderr io.Writer) int {
	cmd := exec.Command(target, args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = stdout
	cmd.Stderr = stderr
	if err := cmd.Run(); err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return exitErr.ExitCode()
		}
		fmt.Fprintf(stderr, "kabibi: relaunch failed: %v\n", err)
		return 1
	}
	return 0
}

func runSelfUpdateCLI(opts cliOptions, stdout, stderr io.Writer) (updated bool, target string, exitCode int) {
	ctx := context.Background()
	localVer := shell.Version()
	remote, err := update.CheckRemote(ctx, nil, update.DefaultURL)
	if err != nil && !opts.forceUpdate {
		fmt.Fprintf(stderr, "kabibi: update check failed: %v\n", err)
		return false, "", 1
	}
	if opts.checkUpdate && !opts.doUpdate && !opts.forceUpdate {
		if remote.Version == "" {
			fmt.Fprintf(stderr, "kabibi: remote version metadata unavailable\n")
			return false, "", 1
		}
		if update.CompareVersions(localVer, remote.Version) < 0 {
			fmt.Fprintf(stdout, "Update available: %s -> %s\n", localVer, remote.Version)
			return false, "", 10
		}
		fmt.Fprintf(stdout, "Kabibi %s is up to date (remote %s)\n", localVer, remote.Version)
		return false, "", 0
	}
	if !opts.forceUpdate && remote.Version != "" && update.CompareVersions(localVer, remote.Version) >= 0 {
		fmt.Fprintf(stdout, "Kabibi %s is already up to date (remote %s)\n", localVer, remote.Version)
		return false, "", 0
	}
	argv0 := ""
	if len(os.Args) > 0 {
		argv0 = os.Args[0]
	}
	target, err = update.ResolveTargetPath(argv0)
	if err != nil {
		fmt.Fprintf(stderr, "kabibi: resolve target path: %v\n", err)
		return false, "", 1
	}
	dir := target
	if i := strings.LastIndexAny(target, `/\`); i >= 0 {
		dir = target[:i]
	}
	fmt.Fprintf(stdout, "Downloading %s...\n", update.DefaultURL)
	tmpPath, err := update.DownloadToTemp(ctx, nil, update.DefaultURL, dir)
	if err != nil {
		fmt.Fprintf(stderr, "kabibi: download failed: %v\n", err)
		return false, "", 1
	}
	verified, _, err := update.VerifyVegetableFile(tmpPath, remote.PoolSHA256)
	if err != nil {
		_ = os.Remove(tmpPath)
		fmt.Fprintf(stderr, "kabibi: verify failed: %v\n", err)
		return false, "", 1
	}
	if err := update.ReplaceCurrentBinary(target, tmpPath); err != nil {
		_ = os.Remove(tmpPath)
		fmt.Fprintf(stderr, "kabibi: replace failed: %v\n", err)
		return false, "", 1
	}
	newVer := verified.Version
	if newVer == "" {
		newVer = remote.Version
	}
	fmt.Fprintf(stdout, "Updated Kabibi: %s -> %s (%s)\n", localVer, newVer, target)
	return true, target, 0
}
