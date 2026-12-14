package shell

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"ai"
)

type RunInput struct {
	_          struct{} `doc:"Execute a shell/terminal command or builtin (such as ls, search, git, web, cdp, curl) inside Kabibi's shell, returning tuned Markdown output or a unified id if still running or truncated." emoji:"💻"`
	Command    string   `json:"command" doc:"The shell command line to execute"`
	TimeoutSec int      `json:"timeout_sec,omitempty" doc:"Seconds to wait before returning a running id (default 15)"`
	KeepANSI   bool     `json:"keep_ansi,omitempty" doc:"Preserve bold/underline attributes while stripping colors (default false)"`
}

type RunReadInput struct {
	_         struct{} `doc:"Read output and state from a running or completed command by its unified id (supports waiting for live output or slicing/searching completed output)." emoji:"📺"`
	ID        int      `json:"id" doc:"Unified command/process id"`
	WaitMs    int      `json:"wait_ms,omitempty" doc:"Milliseconds to wait for new output or exit when running (default 2000, max 30000)"`
	OnlyNew   *bool    `json:"only_new,omitempty" doc:"When reading a live process, return only new output since the last read (default true)"`
	StartLine int      `json:"start_line,omitempty" doc:"Optional 1-based start line for completed/truncated output"`
	EndLine   int      `json:"end_line,omitempty" doc:"Optional 1-based end line (inclusive) for completed/truncated output"`
	Search    string   `json:"search,omitempty" doc:"Optional substring filter for completed/truncated output"`
	KeepANSI  bool     `json:"keep_ansi,omitempty" doc:"Preserve bold/underline attributes (default false)"`
}

type RunSendInput struct {
	_      struct{} `doc:"Send stdin/keystrokes (<enter>, <ctrl+c>, <ctrl+d>, <up>, <esc>, etc.) or a termination signal ('SIGINT', 'SIGTERM', 'SIGKILL') to a running command id." emoji:"⌨️"`
	ID     int      `json:"id" doc:"Unified command/process id"`
	Input  string   `json:"input,omitempty" doc:"Text or symbolic key tokens to send (e.g. 'y<enter>', '<ctrl+c>')" `
	Signal string   `json:"signal,omitempty" doc:"Termination sentinel to send: 'SIGINT', 'SIGTERM', or 'SIGKILL'"`
	WaitMs int      `json:"wait_ms,omitempty" doc:"Milliseconds to wait after sending input before reading output (default 1000)"`
}

type runExecMeta struct {
	ID           int
	StillRunning bool
	ExitCode     int
	Cwd          string
	Markdown     string
}

func registerExecTools(tools map[string]ai.Tool, execSess *ExecutionSession) {
	tools["run"] = ai.NewTool(func(ctx context.Context, in RunInput, feedback ai.LogFeedback) (any, error) {
		if strings.TrimSpace(in.Command) == "" {
			return nil, errors.New("command argument is required")
		}
		lead := ai.ToolLead(RunInput{}, in.Command, 22)
		if feedback != nil {
			feedback(lead)
		}
		meta, err := executeRunTool(ctx, execSess, in)
		if feedback != nil {
			if err != nil {
				feedback(lead + "failed")
			} else if meta.StillRunning {
				feedback(lead + fmt.Sprintf("running (id=%d)", meta.ID))
			} else if meta.ExitCode != 0 {
				feedback(lead + fmt.Sprintf("exit %d", meta.ExitCode))
			} else {
				feedback(lead + "ok")
			}
		}
		if err != nil {
			return nil, err
		}
		return meta.Markdown, nil
	})

	tools["run_read"] = ai.NewTool(func(ctx context.Context, in RunReadInput, feedback ai.LogFeedback) (any, error) {
		if in.ID <= 0 {
			return nil, fmt.Errorf("id must be a positive integer")
		}
		lead := ai.ToolLead(RunReadInput{}, fmt.Sprintf("#%d", in.ID), 18)
		if feedback != nil {
			feedback(lead)
		}
		meta, err := executeRunReadTool(ctx, execSess, in)
		if err != nil {
			if feedback != nil {
				feedback(lead + "failed")
			}
			return nil, err
		}
		if feedback != nil {
			if meta.StillRunning {
				feedback(lead + "running")
			} else if meta.ExitCode != 0 {
				feedback(lead + fmt.Sprintf("exit %d", meta.ExitCode))
			} else {
				feedback(lead + "ok")
			}
		}
		return meta.Markdown, nil
	})

	tools["run_send"] = ai.NewTool(func(ctx context.Context, in RunSendInput, feedback ai.LogFeedback) (any, error) {
		if in.ID <= 0 {
			return nil, fmt.Errorf("id must be a positive integer")
		}
		if in.Input == "" && strings.TrimSpace(in.Signal) == "" {
			return nil, errors.New("either input or signal is required")
		}
		detail := in.Input
		if strings.TrimSpace(in.Signal) != "" {
			detail = in.Signal
		}
		lead := ai.ToolLead(RunSendInput{}, fmt.Sprintf("#%d %s", in.ID, detail), 18)
		if feedback != nil {
			feedback(lead)
		}
		meta, err := executeRunSendTool(ctx, execSess, in)
		if err != nil {
			if feedback != nil {
				feedback(lead + "failed")
			}
			return nil, err
		}
		if feedback != nil {
			if meta.StillRunning {
				feedback(lead + "running")
			} else if strings.TrimSpace(in.Signal) != "" {
				feedback(lead + "signaled")
			} else {
				feedback(lead + "ok")
			}
		}
		return meta.Markdown, nil
	})
}

func executeRunTool(ctx context.Context, execSess *ExecutionSession, in RunInput) (runExecMeta, error) {
	prevCwd := ""
	if execSess != nil {
		prevCwd = filepath.Clean(execSess.Dir())
	}
	formatted, procID, stillRunning, exitCode, runErr := execSess.ExecuteAIToolCommand(
		ctx,
		in.Command,
		in.TimeoutSec,
		in.KeepANSI,
	)
	if runErr != nil {
		return runExecMeta{}, runErr
	}

	plainOut := stripBracketedFooter(formatted)
	curCwd := ""
	if execSess != nil {
		curCwd = filepath.Clean(execSess.Dir())
	}
	cwdChanged := prevCwd != "" && curCwd != "" && curCwd != prevCwd
	md := formatRunResultMarkdown(procID, plainOut, stillRunning, exitCode, curCwd, cwdChanged)
	return runExecMeta{
		ID:           procID,
		StillRunning: stillRunning,
		ExitCode:     exitCode,
		Cwd:          curCwd,
		Markdown:     md,
	}, nil
}

func executeRunReadTool(ctx context.Context, execSess *ExecutionSession, in RunReadInput) (runExecMeta, error) {
	hasSlice := in.StartLine > 0 || in.EndLine > 0 || strings.TrimSpace(in.Search) != ""
	if m, ok := execSess.LookupManagedPTY(in.ID); ok {
		m.mu.Lock()
		alreadyExited := m.exited
		m.mu.Unlock()
		if !alreadyExited || !hasSlice {
			waitMs := clampWaitMs(in.WaitMs, 2000)
			onlyNew := true
			if in.OnlyNew != nil {
				onlyNew = *in.OnlyNew
			}
			if !alreadyExited {
				m.WaitForActivity(ctx, time.Duration(waitMs)*time.Millisecond)
			}
			text, exited, code, _ := m.Snapshot(onlyNew, in.KeepANSI)
			m.mu.Lock()
			cwd := m.Cwd
			m.mu.Unlock()
			md := formatRunReadLiveMarkdown(in.ID, text, !exited, code, cwd)
			return runExecMeta{
				ID:           in.ID,
				StillRunning: !exited,
				ExitCode:     code,
				Cwd:          cwd,
				Markdown:     md,
			}, nil
		}
	}

	rec, ok := execSess.RecordByID(in.ID)
	if !ok {
		return runExecMeta{}, fmt.Errorf("run id=%d not found", in.ID)
	}
	md := formatRecordSliceMarkdown(rec, in.StartLine, in.EndLine, in.Search)
	return runExecMeta{
		ID:           in.ID,
		StillRunning: false,
		ExitCode:     rec.ExitCode,
		Cwd:          rec.Cwd,
		Markdown:     md,
	}, nil
}

func executeRunSendTool(ctx context.Context, execSess *ExecutionSession, in RunSendInput) (runExecMeta, error) {
	m, ok := execSess.LookupManagedPTY(in.ID)
	if !ok {
		return runExecMeta{}, fmt.Errorf("run id=%d not found", in.ID)
	}
	if sig := strings.TrimSpace(in.Signal); sig != "" {
		if err := m.Kill(sig); err != nil {
			return runExecMeta{}, err
		}
		text, exited, code, _ := m.Snapshot(false, false)
		m.mu.Lock()
		cwd := m.Cwd
		m.mu.Unlock()
		md := formatRunReadLiveMarkdown(in.ID, text, !exited, code, cwd)
		return runExecMeta{
			ID:           in.ID,
			StillRunning: !exited,
			ExitCode:     code,
			Cwd:          cwd,
			Markdown:     md,
		}, nil
	}

	if err := m.WriteKeys(in.Input); err != nil {
		return runExecMeta{}, err
	}
	waitMs := clampWaitMs(in.WaitMs, 1000)
	m.WaitForActivity(ctx, time.Duration(waitMs)*time.Millisecond)
	text, exited, code, _ := m.Snapshot(true, false)
	m.mu.Lock()
	cwd := m.Cwd
	m.mu.Unlock()
	md := formatRunReadLiveMarkdown(in.ID, text, !exited, code, cwd)
	return runExecMeta{
		ID:           in.ID,
		StillRunning: !exited,
		ExitCode:     code,
		Cwd:          cwd,
		Markdown:     md,
	}, nil
}

func clampWaitMs(waitMs, def int) int {
	if waitMs <= 0 {
		return def
	}
	if waitMs > 30000 {
		return 30000
	}
	return waitMs
}

func stripBracketedFooter(formatted string) string {
	if idx := strings.LastIndex(formatted, "\n["); idx >= 0 {
		return formatted[:idx]
	}
	if strings.HasPrefix(formatted, "[") {
		return ""
	}
	return formatted
}

func formatRunResultMarkdown(id int, output string, stillRunning bool, exitCode int, cwd string, cwdChanged bool) string {
	output = strings.TrimRight(output, "\r\n")
	if stillRunning {
		var b strings.Builder
		fmt.Fprintf(&b, "*Running* (`id: %d`, `cwd: %s`)\n", id, filepath.ToSlash(cwd))
		if output != "" {
			b.WriteString("\n```text\n")
			b.WriteString(truncateToolOutput(output))
			b.WriteString("\n```\n")
		}
		fmt.Fprintf(&b, "\nUse `run_read` or `run_send` with `id=%d`.", id)
		return b.String()
	}

	truncated := len(output) > maxKabibiToolOutput
	body := output
	if truncated {
		body = output[:maxKabibiToolOutput]
	}

	var b strings.Builder
	if body != "" {
		b.WriteString("```text\n")
		b.WriteString(body)
		b.WriteString("\n```")
	}

	var notes []string
	if exitCode != 0 {
		notes = append(notes, fmt.Sprintf("exit %d", exitCode))
	}
	if cwdChanged && cwd != "" {
		notes = append(notes, fmt.Sprintf("cwd: %s", filepath.ToSlash(cwd)))
	}
	if truncated {
		notes = append(notes, fmt.Sprintf("truncated (`id=%d`, total lines: %d; use `run_read` to inspect more)", id, countOutputLines(output)))
	}
	if len(notes) > 0 {
		if b.Len() > 0 {
			b.WriteString("\n\n")
		}
		b.WriteByte('*')
		b.WriteString(strings.Join(notes, " | "))
		b.WriteByte('*')
	} else if b.Len() == 0 {
		return "*(done)*"
	}
	return b.String()
}

func formatRunReadLiveMarkdown(id int, output string, stillRunning bool, exitCode int, cwd string) string {
	output = strings.TrimRight(output, "\r\n")
	var b strings.Builder
	if stillRunning {
		fmt.Fprintf(&b, "*Running* (`id: %d`, `cwd: %s`)", id, filepath.ToSlash(cwd))
	} else if exitCode != 0 {
		fmt.Fprintf(&b, "*Exited %d* (`id: %d`)", exitCode, id)
	} else {
		fmt.Fprintf(&b, "*Exited 0* (`id: %d`)", id)
	}
	if output != "" {
		b.WriteString("\n\n```text\n")
		b.WriteString(truncateToolOutput(output))
		b.WriteString("\n```")
	}
	return b.String()
}

func formatRecordSliceMarkdown(rec CommandRecord, startLine, endLine int, search string) string {
	raw := strings.ReplaceAll(rec.Output, "\r\n", "\n")
	trimmed := strings.TrimSuffix(raw, "\n")
	var lines []string
	if trimmed != "" {
		lines = strings.Split(trimmed, "\n")
	}

	var content string
	if strings.TrimSpace(search) != "" {
		needle := strings.ToLower(search)
		var matches []string
		for i, ln := range lines {
			if strings.Contains(strings.ToLower(ln), needle) {
				matches = append(matches, fmt.Sprintf("%d: %s", i+1, ln))
			}
		}
		content = strings.Join(matches, "\n")
	} else if startLine > 0 || endLine > 0 {
		start := startLine
		if start <= 0 {
			start = 1
		}
		end := endLine
		if end <= 0 || end > len(lines) {
			end = len(lines)
		}
		if start <= len(lines) && start <= end {
			content = strings.Join(lines[start-1:end], "\n")
		}
	} else {
		content = trimmed
	}

	var b strings.Builder
	fmt.Fprintf(&b, "*Run `id=%d` (`%s`, exit %d, %d lines)*", rec.ID, strings.TrimSpace(rec.Command), rec.ExitCode, len(lines))
	if content != "" {
		b.WriteString("\n\n```text\n")
		b.WriteString(truncateToolOutput(content))
		b.WriteString("\n```")
	} else {
		b.WriteString("\n\n*(no matching output)*")
	}
	return b.String()
}
