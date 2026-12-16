package filemanager

import (
	"os"
	"strings"
	"testing"

	"golang.org/x/text/language"
	"golang.org/x/text/message"
)

func cellBufText(buf CellBuf) string {
	lines := make([]string, buf.Height)
	for y := 0; y < buf.Height; y++ {
		var line strings.Builder
		for x := 0; x < buf.Width; x++ {
			g := buf.Get(x, y).Grapheme
			if g == "" {
				continue
			}
			line.WriteString(g)
		}
		lines[y] = strings.TrimRight(line.String(), " ")
	}
	return strings.Join(lines, "\n")
}

func TestRenderFilePaneSnapshot_SingleColumnDetailsAndTotal(t *testing.T) {
	buf := renderFilePane(paneRenderState{
		Title:   "proj",
		Width:   32,
		Height:  9,
		Focused: true,
		Items: []fileItem{
			{name: "..", isDir: true, metaLoaded: true, mode: os.ModeDir | 0o755},
			{name: "src", isDir: true, metaLoaded: true, mode: os.ModeDir | 0o755},
			{name: "run.sh", isExec: true, metaLoaded: true, size: 2048, mode: 0o755},
			{name: "notes.txt", selected: true, metaLoaded: true, size: 1234, mode: 0o644},
		},
		SelectedIdx:   2,
		StatsDone:     true,
		NumberPrinter: message.NewPrinter(language.English),
	})

	want := strings.Join([]string{
		"┌──────────── proj ────────────┐",
		"│..                            │",
		"│src                           │",
		"│run.sh*                       │",
		"│•notes.txt                    │",
		"│                              │",
		"├──────────────────────────────┤",
		"│run.sh   [X] -rwxr-xr-x 2,048b│",
		"└───[2]──3,282b────────────────┘",
	}, "\n")
	if got := cellBufText(buf); got != want {
		t.Fatalf("snapshot mismatch:\ngot:\n%s\n\nwant:\n%s", got, want)
	}
}

func TestRenderFilePaneSnapshot_MultiColumnScrollAndClip(t *testing.T) {
	buf := renderFilePane(paneRenderState{
		Title:           "wide",
		Width:           40,
		Height:          7,
		Focused:         false,
		FirstVisibleCol: 1,
		SelectedIdx:     4,
		StatsDone:       true,
		NumberPrinter:   message.NewPrinter(language.English),
		Items: []fileItem{
			{name: "a", metaLoaded: true, size: 10, mode: 0o644},
			{name: "b", metaLoaded: true, size: 10, mode: 0o644},
			{name: "c", metaLoaded: true, size: 10, mode: 0o644},
			{name: "d", metaLoaded: true, size: 10, mode: 0o644},
			{name: "very-long-file-name-here", metaLoaded: true, size: 10, mode: 0o644},
			{name: "f", metaLoaded: true, size: 10, mode: 0o644},
			{name: "g", metaLoaded: true, size: 10, mode: 0o644},
		},
	})

	want := strings.Join([]string{
		"┌──────────────── wide ────────────────┐",
		"│d                  g                  │",
		"│very-long-file-…                      │",
		"│f                                     │",
		"├──────────────────────────────────────┤",
		"│very-long-file-name-he  -rw-r--r-- 10b│",
		"└───[7]──70b───────────────────────────┘",
	}, "\n")
	if got := cellBufText(buf); got != want {
		t.Fatalf("snapshot mismatch:\ngot:\n%s\n\nwant:\n%s", got, want)
	}
}

func TestRenderFilePaneSnapshot_SearchOverlay(t *testing.T) {
	buf := renderFilePane(paneRenderState{
		Title:         "find",
		Width:         28,
		Height:        7,
		Focused:       true,
		SelectedIdx:   1,
		StatsDone:     true,
		Searching:     true,
		SearchText:    []rune("no"),
		SearchPos:     1,
		SearchMatch:   true,
		NumberPrinter: message.NewPrinter(language.English),
		Items: []fileItem{
			{name: "alpha", metaLoaded: true, size: 10, mode: 0o644},
			{name: "notes", metaLoaded: true, size: 20, mode: 0o644},
		},
	})

	want := strings.Join([]string{
		"┌────────── find ──────────┐",
		"│alpha                     │",
		"│notes                     │",
		"│                          │",
		"├──────────────────────────┤",
		"│notes       -rw-r--r-- 20b│",
		"└─────────────────────[n|o]┘",
	}, "\n")
	if got := cellBufText(buf); got != want {
		t.Fatalf("snapshot mismatch:\ngot:\n%s\n\nwant:\n%s", got, want)
	}
}

func TestRenderFilePaneSnapshot_RetainedMetaWhileStatsLoading(t *testing.T) {
	buf := renderFilePane(paneRenderState{
		Title:         "load",
		Width:         28,
		Height:        7,
		Focused:       true,
		SelectedIdx:   0,
		StatsDone:     false,
		HasLastTotal:  true,
		LastTotal:     512,
		LastMeta:      retainedMeta{size: 42, mode: 0o444, valid: true},
		NumberPrinter: message.NewPrinter(language.English),
		Items: []fileItem{
			{name: "pending.txt", metaLoaded: false},
		},
	})

	want := strings.Join([]string{
		"┌────────── load ──────────┐",
		"│pending.txt               │",
		"│                          │",
		"│                          │",
		"├──────────────────────────┤",
		"│pendin  [R] -r--r--r-- 42b│",
		"└───[1]──512b──────────────┘",
	}, "\n")
	if got := cellBufText(buf); got != want {
		t.Fatalf("snapshot mismatch:\ngot:\n%s\n\nwant:\n%s", got, want)
	}
}
