package shell

import (
	"context"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"os"
	"path/filepath"
	"strings"

	"ai"
	"github.com/mavity/rusticated/kabibi/tools/fabric"
	"github.com/mavity/rusticated/kabibi/tools/filelist"
	"github.com/mavity/rusticated/kabibi/tools/hashline"
	"github.com/mavity/rusticated/kabibi/tools/ocr"
)

type FileReadInput struct {
	_          struct{} `doc:"Read a file with optional line ranges, 4-tier search filtering, indentation fabric expansion, LINE:HASH| anchors for safe editing, and transparent image OCR." emoji:"📖"`
	Path       string   `json:"path" doc:"File path relative to current working directory"`
	StartLine  int      `json:"start_line,omitempty" doc:"1-based start line (optional)"`
	EndLine    int      `json:"end_line,omitempty" doc:"1-based end line (optional)"`
	Search     string   `json:"search,omitempty" doc:"Filter file to blocks matching query. Tries exact -> regex -> fuzzy -> semantic embeddings."`
	SearchMode string   `json:"search_mode,omitempty" doc:"Search mode: 'auto', 'plain', 'regex', or 'semantic' (default 'auto')"`
	Hashline   *bool    `json:"hashline,omitempty" doc:"Prefix lines with LINE:HASH| (e.g. '42:a3|code') and file header [path#TAG] for safe editing with file_write. Default true."`
}

type FileWriteInput struct {
	_       struct{}          `doc:"Create/overwrite a file with content (no anchors) or apply atomic hashline-anchored edits (with LINE:HASH anchors from file_read)." emoji:"✏️"`
	Path    string            `json:"path" doc:"File path (may include #TAG from file_read, e.g. 'main.go#8f2a')"`
	Content *string           `json:"content,omitempty" doc:"Full file content to create or overwrite the file (mutually exclusive with edits)"`
	Edits   []hashline.EditOp `json:"edits,omitempty" doc:"List of hashline edit operations applied atomically (mutually exclusive with content)"`
}

type FindFilesInput struct {
	_           struct{} `doc:"Find files by structural path patterns and semantic or literal content." emoji:"🔎"`
	Directory   string   `json:"directory,omitempty" doc:"Root directory to search (relative to current working directory or absolute; defaults to current working directory)."`
	FindPaths   string   `json:"find_paths,omitempty" doc:"Structural glob, exact path/name, or directory prefix (e.g. '**/*.go', 'ai/', 'README.md'). Never semantic. Defaults to '**' (all paths under directory)."`
	FindContent string   `json:"find_content,omitempty" doc:"Literal text or natural-language concept to search inside file contents. Semantic search is on by default whenever this is set."`
	NoSemantic  bool     `json:"no_semantic,omitempty" doc:"Disable semantic embeddings; only literal content matching is used. Default false. Has no effect without find_content."`
	MaxResults  int      `json:"max_results,omitempty" doc:"Maximum entries to return (default 50)."`
}

func findFilesOptions(ctx context.Context, in FindFilesInput, embedder ai.PartEmbedder) filelist.Options {
	findPaths := strings.TrimSpace(in.FindPaths)
	if findPaths == "" {
		findPaths = "**"
	}
	options := filelist.Options{
		Context:     ctx,
		FindPaths:   findPaths,
		FindContent: strings.TrimSpace(in.FindContent),
		NoSemantic:  in.NoSemantic,
		MaxResults:  in.MaxResults,
		Embedder:    embedder,
	}
	if ai.Verbose {
		options.OnDiagnostic = func(message string) {
			fmt.Fprintf(os.Stderr, "[ai find-files] %s\n", message)
		}
	}
	return options
}

func findFilesDirectory(cwd string, in FindFilesInput) string {
	return resolveShellPath(cwd, in.Directory)
}

func resolveShellPath(cwd, target string) string {
	cleanTarget, _ := hashline.SplitPathAndTag(strings.TrimSpace(target))
	if cleanTarget == "" {
		return cwd
	}
	if filepath.IsAbs(cleanTarget) {
		return filepath.Clean(cleanTarget)
	}
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	return filepath.Clean(filepath.Join(cwd, cleanTarget))
}

func displayRelPath(cwd, absPath string) string {
	if cwd != "" {
		if rel, err := filepath.Rel(cwd, absPath); err == nil && !strings.HasPrefix(rel, "..") {
			return filepath.ToSlash(rel)
		}
	}
	return filepath.ToSlash(absPath)
}

func isImageFileExtension(p string) bool {
	switch strings.ToLower(filepath.Ext(p)) {
	case ".png", ".jpg", ".jpeg", ".webp", ".gif":
		return true
	default:
		return false
	}
}

func inspectImageMetadataLines(absPath string, rawBytes []byte) []string {
	var lines []string
	cfg, format, err := image.DecodeConfig(strings.NewReader(string(rawBytes)))
	if err == nil {
		lines = append(lines, fmt.Sprintf("[image: %s | format: %s | dimensions: %dx%d | size: %d bytes]",
			filepath.Base(absPath), format, cfg.Width, cfg.Height, len(rawBytes)))
	} else {
		lines = append(lines, fmt.Sprintf("[image: %s | size: %d bytes]", filepath.Base(absPath), len(rawBytes)))
	}
	return lines
}

func registerFileTools(tools map[string]ai.Tool, execSess *ExecutionSession) {
	tools["file_read"] = ai.NewSessionTool(func(ctx context.Context, tc *ai.ToolContext, in FileReadInput) (any, error) {
		if strings.TrimSpace(in.Path) == "" {
			return nil, errors.New("path argument is required")
		}
		cwd := shellInvocationDir(ctx, execSess)
		resolved := resolveShellPath(cwd, in.Path)
		relDisp := displayRelPath(cwd, resolved)

		var feedback ai.LogFeedback
		var embedder ai.PartEmbedder
		if tc != nil {
			feedback = tc.Feedback
			embedder = tc.PartEmbedder()
		}
		lead := ai.ToolLead(FileReadInput{}, filepath.Base(resolved), 18)
		if feedback != nil {
			feedback(lead)
		}

		info, err := os.Stat(resolved)
		if err != nil {
			if feedback != nil {
				feedback(lead + "failed")
			}
			return nil, err
		}
		data, err := os.ReadFile(resolved)
		if err != nil {
			if feedback != nil {
				feedback(lead + "failed")
			}
			return nil, err
		}

		useHashline := true
		if in.Hashline != nil {
			useHashline = *in.Hashline
		}

		if isImageFileExtension(resolved) {
			imgLines := ocr.ExtractImageLines(ctx, resolved, data, false)
			imgRaw := []byte(strings.Join(imgLines, "\n"))
			var imgRanges []hashline.Range
			note := "image OCR"
			if strings.TrimSpace(in.Search) != "" {
				res := fabric.SearchAndExpandContext(
					ctx,
					resolved,
					info.ModTime().UnixNano(),
					imgLines,
					in.Search,
					in.SearchMode,
					embedder,
					fabric.DefaultTotalBudget,
				)
				if res.Err != nil {
					return nil, fmt.Errorf("search OCR text in %s: %w", relDisp, res.Err)
				}
				imgRanges = res.Ranges
				note = fabric.FormatMatchNote(len(imgLines), res, in.Search)
			}
			formatted := hashline.FormatHashlines(relDisp, imgRaw, imgRanges, note, useHashline)
			if feedback != nil {
				feedback(lead + "image ocr")
			}
			return truncateToolOutput(formatted), nil
		}

		allLines := hashline.SplitLines(string(data))
		totalLines := len(allLines)

		var ranges []hashline.Range
		var summaryNote string
		if strings.TrimSpace(in.Search) != "" {
			res := fabric.SearchAndExpandContext(
				ctx,
				resolved,
				info.ModTime().UnixNano(),
				allLines,
				in.Search,
				in.SearchMode,
				embedder,
				fabric.DefaultTotalBudget,
			)
			if res.Err != nil {
				return nil, fmt.Errorf("search file %s: %w", relDisp, res.Err)
			}
			ranges = res.Ranges
			summaryNote = fabric.FormatMatchNote(totalLines, res, in.Search)
		} else if in.StartLine > 0 || in.EndLine > 0 {
			start := in.StartLine
			if start <= 0 {
				start = 1
			}
			end := in.EndLine
			if end <= 0 || end > totalLines {
				end = totalLines
			}
			if start <= totalLines && start <= end {
				ranges = []hashline.Range{{Start: start, End: end}}
				summaryNote = fmt.Sprintf("lines %d-%d of %d", start, end, totalLines)
			} else {
				summaryNote = fmt.Sprintf("empty range %d-%d of %d", start, end, totalLines)
			}
		} else {
			if totalLines > 0 {
				ranges = []hashline.Range{{Start: 1, End: totalLines}}
			}
			summaryNote = fmt.Sprintf("lines 1-%d", totalLines)
		}

		formatted := hashline.FormatHashlines(relDisp, data, ranges, summaryNote, useHashline)
		if feedback != nil {
			feedback(lead + fmt.Sprintf("%d bytes read", len(data)))
		}
		return truncateToolOutput(formatted), nil
	})

	tools["file_write"] = ai.NewTool(func(ctx context.Context, in FileWriteInput, feedback ai.LogFeedback) (any, error) {
		if strings.TrimSpace(in.Path) == "" {
			return nil, errors.New("path argument is required")
		}
		hasContent := in.Content != nil
		hasEdits := len(in.Edits) > 0
		if hasContent && hasEdits {
			return nil, errors.New("provide either content or edits, not both")
		}
		if !hasContent && !hasEdits {
			return nil, errors.New("provide either content (to write/overwrite) or edits (for anchored edits)")
		}

		cwd := shellInvocationDir(ctx, execSess)
		resolved := resolveShellPath(cwd, in.Path)
		relDisp := displayRelPath(cwd, resolved)
		lead := ai.ToolLead(FileWriteInput{}, filepath.Base(resolved), 18)
		if feedback != nil {
			feedback(lead)
		}

		if hasEdits {
			res, err := hashline.ApplyHashlineEdits(resolved, relDisp, in.Edits)
			if err != nil {
				if feedback != nil {
					feedback(lead + "failed")
				}
				return nil, err
			}
			if feedback != nil {
				feedback(lead + fmt.Sprintf("%d hunk(s)", res.AppliedHunk))
			}
			var b strings.Builder
			fmt.Fprintf(&b, "Updated `%s` (%d hunk(s)", res.Header, res.AppliedHunk)
			if res.Relocated > 0 {
				fmt.Fprintf(&b, ", %d relocated", res.Relocated)
			}
			b.WriteString(").")
			if strings.TrimSpace(res.Snippet) != "" {
				b.WriteString("\n\n```text\n")
				b.WriteString(strings.TrimRight(res.Snippet, "\r\n"))
				b.WriteString("\n```")
			}
			return b.String(), nil
		}

		if err := os.MkdirAll(filepath.Dir(resolved), 0o755); err != nil {
			if feedback != nil {
				feedback(lead + "failed")
			}
			return nil, err
		}
		raw := []byte(*in.Content)
		if err := os.WriteFile(resolved, raw, 0o644); err != nil {
			if feedback != nil {
				feedback(lead + "failed")
			}
			return nil, err
		}
		if feedback != nil {
			feedback(lead + "ok")
		}
		tag := hashline.ComputeFileTag(raw)
		return fmt.Sprintf("Wrote `[%s#%s]` (%d bytes).", relDisp, tag, len(raw)), nil
	})
}

func runFindFilesSearch(ctx context.Context, execSess *ExecutionSession, embedder ai.PartEmbedder, in FindFilesInput) (string, error) {
	options := findFilesOptions(ctx, in, embedder)
	cwd := shellInvocationDir(ctx, execSess)
	directory := findFilesDirectory(cwd, in)
	return filelist.ListFiles(directory, options)
}

func findFilesBuiltinTool(execSess *ExecutionSession) ai.Tool {
	return ai.NewSessionTool(func(ctx context.Context, tc *ai.ToolContext, in FindFilesInput) (any, error) {
		var embedder ai.PartEmbedder
		var feedback ai.LogFeedback
		if tc != nil {
			feedback = tc.Feedback
			embedder = tc.PartEmbedder()
		}
		options := findFilesOptions(ctx, in, embedder)
		cwd := shellInvocationDir(ctx, execSess)
		directory := findFilesDirectory(cwd, in)
		leadArg := options.FindContent
		if leadArg == "" {
			leadArg = options.FindPaths
		}
		lead := ai.ToolLead(FindFilesInput{}, leadArg, 18)
		if feedback != nil {
			feedback(lead)
		}
		table, err := filelist.ListFiles(directory, options)
		if err != nil {
			if feedback != nil {
				feedback(lead + "failed")
			}
			return nil, err
		}
		if feedback != nil {
			feedback(lead + "ok")
		}
		return table, nil
	})
}
