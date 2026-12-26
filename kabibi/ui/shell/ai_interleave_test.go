package shell

import (
	"strings"
	"testing"

	"github.com/mavity/rusticated/kabibi/ui/terminal"
)

func cellBufText(buf terminal.CellBuf) string {
	var b strings.Builder
	for y := 0; y < buf.Height; y++ {
		for x := 0; x < buf.Width; x++ {
			b.WriteString(buf.Get(x, y).Grapheme)
		}
		b.WriteByte('\n')
	}
	return b.String()
}

func TestRenderStackBlocksInterleavesThoughtsAndTools(t *testing.T) {
	s := &Shell{
		running:     true,
		activeBlock: 0,
		blocks: []CommandBlock{
			{
				Kind:   BlockAITurn,
				Source: SourceUserShell,
				Prompt: "> ",
				Input:  "check files",
				Status: StatusActive,
			},
		},
	}

	// Thought before first tool call.
	appendAISegmentLocked(&s.blocks[0], true, "first thought")
	s.blocks[0].thoughtLen += len("first thought")

	// First tool call.
	s.OnAICommandStart("echo first-cmd", "/tmp")

	// Thought after first tool call (with Output still empty and AnimLine empty).
	appendAISegmentLocked(&s.blocks[0], true, "second thought")
	s.blocks[0].thoughtLen += len("second thought")

	// Verify second thought is visible even while streaming with no Output/AnimLine.
	renderedMid, _ := s.renderStackBlocksLocked(80)
	var midJoined strings.Builder
	for _, buf := range renderedMid {
		midJoined.WriteString(cellBufText(buf))
	}
	midText := midJoined.String()
	idxT1 := strings.Index(midText, "first thought")
	idxC1 := strings.Index(midText, "echo first-cmd")
	idxT2 := strings.Index(midText, "second thought")
	if idxT1 < 0 || idxC1 < 0 || idxT2 < 0 {
		t.Fatalf("missing segment during streaming: t1=%d c1=%d t2=%d\n%s", idxT1, idxC1, idxT2, midText)
	}
	if !(idxT1 < idxC1 && idxC1 < idxT2) {
		t.Fatalf("expected order first thought < echo first-cmd < second thought, got %d, %d, %d", idxT1, idxC1, idxT2)
	}

	// Second tool call + final answer.
	s.OnAICommandStart("echo second-cmd", "/tmp")
	s.blocks[0].Output.WriteString("final answer")
	appendAISegmentLocked(&s.blocks[0], false, "final answer")
	s.blocks[0].Status = StatusSuccess

	rendered, _ := s.renderStackBlocksLocked(80)
	var joined strings.Builder
	for _, buf := range rendered {
		joined.WriteString(cellBufText(buf))
	}
	fullText := joined.String()

	order := []string{
		"check files",
		"first thought",
		"echo first-cmd",
		"second thought",
		"echo second-cmd",
		"final answer",
	}
	prev := -1
	for _, token := range order {
		pos := strings.Index(fullText, token)
		if pos < 0 {
			t.Fatalf("missing %q in rendered output:\n%s", token, fullText)
		}
		if pos <= prev {
			t.Fatalf("expected %q after offset %d, got %d\n%s", token, prev, pos, fullText)
		}
		prev = pos
	}
}
