package shell

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"ai"
	"github.com/mavity/rusticated/kabibi/tools/hashline"
	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func TestMainAgentTools_FileReadHashlineAndWrite(t *testing.T) {
	dir := t.TempDir()
	srcPath := filepath.Join(dir, "service.go")
	srcContent := strings.Join([]string{
		"package service",
		"",
		"func Alpha() string {",
		"\tx := \"hello\"",
		"\treturn x",
		"}",
		"",
		"func Beta() string {",
		"\ttargetMarker := \"initial\"",
		"\treturn targetMarker",
		"}",
		"",
	}, "\n")
	if err := os.WriteFile(srcPath, []byte(srcContent), 0o644); err != nil {
		t.Fatal(err)
	}

	es, err := NewExecutionSession(dir)
	if err != nil {
		t.Fatal(err)
	}
	tools := BuildKabibiTools(es)

	// 1. file_read with search="targetMarker" returns fabric-expanded hashline output.
	readOut, err := tools["file_read"].Execute(context.Background(), ai.ToolCall{
		Name:         "file_read",
		RawArguments: json.RawMessage(`{"path":"service.go","search":"targetMarker"}`),
	}, nil)
	if err != nil {
		t.Fatalf("file_read search failed: %v", err)
	}
	hashlinesStr, ok := readOut.(string)
	if !ok {
		t.Fatalf("file_read result = %T, want formatted string", readOut)
	}
	if !strings.Contains(hashlinesStr, "func Beta() string {") {
		t.Fatalf("expected fabric expansion to include enclosing Beta header:\n%s", hashlinesStr)
	}
	if strings.Contains(hashlinesStr, "func Alpha()") {
		t.Fatalf("expected Alpha() to be folded out of search slice:\n%s", hashlinesStr)
	}

	tagStart := strings.Index(hashlinesStr, "[service.go#")
	if tagStart < 0 {
		t.Fatalf("file_read output has no path tag:\n%s", hashlinesStr)
	}
	tagStart += len("[service.go#")
	tagEnd := strings.IndexByte(hashlinesStr[tagStart:], ']')
	if tagEnd < 0 {
		t.Fatalf("file_read output has an unterminated path tag:\n%s", hashlinesStr)
	}

	// 2. file_write using a LINE:HASH anchor replaces line 9 cleanly.
	line9Hash := hashline.ComputeLineHash("\ttargetMarker := \"initial\"")
	editArgs, err := json.Marshal(map[string]any{
		"path": "service.go#" + hashlinesStr[tagStart:tagStart+tagEnd],
		"edits": []map[string]any{
			{
				"op":           "replace",
				"start_anchor": "9:" + line9Hash,
				"content":      "\ttargetMarker := \"updated_via_hashline\"",
			},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	editOut, err := tools["file_write"].Execute(context.Background(), ai.ToolCall{
		Name:         "file_write",
		RawArguments: editArgs,
	}, nil)
	if err != nil {
		t.Fatalf("file_write failed: %v", err)
	}
	if !strings.Contains(editOut.(string), "1 hunk") {
		t.Fatalf("expected one applied hunk, got %v", editOut)
	}

	updatedBytes, err := os.ReadFile(srcPath)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(updatedBytes), "updated_via_hashline") {
		t.Fatalf("expected file to contain updated_via_hashline:\n%s", string(updatedBytes))
	}
}

func TestMainAgentTools_GutterStripeAndRunLifecycle(t *testing.T) {
	dir := t.TempDir()
	sh := New(ShellOptions{
		WorkingDir: dir,
	})
	defer sh.Close()

	tools := BuildKabibiTools(sh.ExecutionSession())

	// 1. A fast run creates a SourceAITool block with a background-colored space gutter.
	runOut, err := tools["run"].Execute(context.Background(), ai.ToolCall{
		Name:         "run",
		RawArguments: json.RawMessage(`{"command":"echo gutter_test_ok","timeout_sec":5}`),
	}, nil)
	if err != nil {
		t.Fatalf("run failed: %v", err)
	}
	runOutput, ok := runOut.(string)
	if !ok || !strings.Contains(runOutput, "gutter_test_ok") {
		t.Fatalf("expected settled successful run output, got %#v", runOut)
	}

	// Verify the UI Shell created a SourceAITool block and rendered column 0 as a non-printable colored space.
	blocks := sh.Blocks()
	var foundAIBlock *CommandBlock
	for i := range blocks {
		if blocks[i].Source == SourceAITool {
			foundAIBlock = &blocks[i]
			break
		}
	}
	if foundAIBlock == nil {
		t.Fatal("expected SourceAITool CommandBlock to be added to Shell")
	}
	buf := renderBlock(*foundAIBlock, 80)
	if got := buf.Get(0, 0); got.Grapheme != " " || got.Style.Background() != terminal.Color(0x00ff00) {
		t.Fatalf("expected col 0 of SourceAITool block to be a green background-colored space, got %#v", got)
	}
	if got := buf.Get(1, 0).Grapheme; got != " " {
		t.Fatalf("expected col 1 of SourceAITool block to be ' ', got %q", got)
	}

	// 2. run_read retrieves the completed command by its session record id.
	records := sh.ExecutionSession().Records()
	if len(records) == 0 {
		t.Fatal("run did not create an execution record")
	}
	if records[len(records)-1].ExitCode != 0 {
		t.Fatalf("run exit code = %d, want 0", records[len(records)-1].ExitCode)
	}
	readArgs, err := json.Marshal(map[string]any{
		"id":       records[len(records)-1].ID,
		"wait_ms":  50,
		"only_new": false,
	})
	if err != nil {
		t.Fatal(err)
	}
	readOut, err := tools["run_read"].Execute(context.Background(), ai.ToolCall{
		Name:         "run_read",
		RawArguments: readArgs,
	}, nil)
	if err != nil {
		t.Fatalf("run_read failed: %v", err)
	}
	if !strings.Contains(readOut.(string), "gutter_test_ok") ||
		!strings.Contains(readOut.(string), "Exited 0") {
		t.Fatalf("run_read output = %#v, want completed command output", readOut)
	}
}
