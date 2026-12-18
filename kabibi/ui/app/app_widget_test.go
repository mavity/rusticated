package app

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/charmbracelet/x/input"
)

func TestAppWidgetPanelPathAndFileInsertShortcuts(t *testing.T) {
	leftDir := t.TempDir()
	rightDir := t.TempDir()
	sampleFile := "hello.txt"
	if err := os.WriteFile(filepath.Join(leftDir, sampleFile), []byte("hi"), 0o644); err != nil {
		t.Fatal(err)
	}

	w := NewWidget(AppWidgetOptions{
		WorkingDir:    leftDir,
		PanelsVisible: true,
		DisableAI:     true,
	})
	defer w.Close()

	w.panels.Left.SetDir(leftDir)
	w.panels.Right.SetDir(rightDir)

	// Select sampleFile in the left pane.
	for i := 0; i < 5; i++ {
		if item, ok := w.panels.Left.SelectedItem(); ok && item.Name() == sampleFile {
			break
		}
		w.HandleEvent(input.KeyPressEvent{Code: input.KeyDown})
	}

	// Ctrl+[ inserts left panel directory path.
	w.sh.Input().Reset()
	if !w.HandleEvent(input.KeyPressEvent{Code: '[', Mod: input.ModCtrl}) {
		t.Fatal("expected Ctrl+[ to be handled")
	}
	if got, want := w.sh.Input().Value(), shellQuoteFilename(leftDir); got != want {
		t.Fatalf("Ctrl+[ inserted %q, want %q", got, want)
	}

	// Ctrl+] inserts right panel directory path.
	w.sh.Input().Reset()
	if !w.HandleEvent(input.KeyPressEvent{Code: ']', Mod: input.ModCtrl}) {
		t.Fatal("expected Ctrl+] to be handled")
	}
	if got, want := w.sh.Input().Value(), shellQuoteFilename(rightDir); got != want {
		t.Fatalf("Ctrl+] inserted %q, want %q", got, want)
	}

	// Ctrl+Enter inserts selected filename.
	w.sh.Input().Reset()
	if !w.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter, Mod: input.ModCtrl}) {
		t.Fatal("expected Ctrl+Enter to be handled")
	}
	if got, want := w.sh.Input().Value(), shellQuoteFilename(sampleFile); got != want {
		t.Fatalf("Ctrl+Enter inserted %q, want %q", got, want)
	}

	// Ctrl+Shift+Enter inserts selected file's absolute path.
	w.sh.Input().Reset()
	if !w.HandleEvent(input.KeyPressEvent{Code: input.KeyEnter, Mod: input.ModCtrl | input.ModShift}) {
		t.Fatal("expected Ctrl+Shift+Enter to be handled")
	}
	wantAbs := shellQuoteFilename(filepath.Join(leftDir, sampleFile))
	if got := w.sh.Input().Value(); got != wantAbs {
		t.Fatalf("Ctrl+Shift+Enter inserted %q, want %q", got, wantAbs)
	}
}
