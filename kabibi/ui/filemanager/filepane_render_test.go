package filemanager

import (
	"os"
	"strings"
	"testing"
	"time"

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
		"│run.sh▸                       │",
		"│notes.txt ✓                   │",
		"│                              │",
		"├─✓─[1]──1,234b────────────────┤",
		"│run.sh  [X] -rwxr-xr-x  2,048b│",
		"└───[3]──3,282b────────────────┘",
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
		"│d                                     │",
		"│very-long-file-name-here              │",
		"│f                                     │",
		"├──────────────────────────────────────┤",
		"│very-long-file-name-h  -rw-r--r--  10b│",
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
		"│notes      -rw-r--r--  20b│",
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
		"│pendi  [R] -r--r--r--  42b│",
		"└───[1]──512b──────────────┘",
	}, "\n")
	if got := cellBufText(buf); got != want {
		t.Fatalf("snapshot mismatch:\ngot:\n%s\n\nwant:\n%s", got, want)
	}
}

func newTestBuf(width, height int) CellBuf {
	buf := NewCellBuf(width, height)
	buf.Fill(Rect{X: 0, Y: 0, W: width, H: height}, makeCell(' ', colorWhite, colorBlue, false))
	return buf
}

func TestRenderPaneEntry_StatesAndTruncation(t *testing.T) {
	tests := []struct {
		name       string
		width      int
		colWidth   int
		maxX       int
		item       fileItem
		isSelected bool
		want       string
	}{
		{
			name:     "regular_file",
			width:    14,
			colWidth: 12,
			maxX:     13,
			item:     fileItem{name: "notes.txt"},
			want:     " notes.txt",
		},
		{
			name:       "selected_directory",
			width:      12,
			colWidth:   10,
			maxX:       11,
			item:       fileItem{name: "src", isDir: true},
			isSelected: true,
			want:       " src",
		},
		{
			name:     "parent_dir_ignores_mark_and_exec",
			width:    12,
			colWidth: 10,
			maxX:     11,
			item:     fileItem{name: "..", isDir: true, isExec: true, selected: true},
			want:     " ..",
		},
		{
			name:     "executable_file",
			width:    12,
			colWidth: 10,
			maxX:     11,
			item:     fileItem{name: "run.sh", isExec: true},
			want:     " run.sh▸",
		},
		{
			name:     "marked_file",
			width:    16,
			colWidth: 14,
			maxX:     15,
			item:     fileItem{name: "notes.txt", selected: true},
			want:     " notes.txt ✓",
		},
		{
			name:     "marked_executable_file",
			width:    14,
			colWidth: 12,
			maxX:     13,
			item:     fileItem{name: "run.sh", isExec: true, selected: true},
			want:     " run.sh▸ ✓",
		},
		{
			name:     "truncated_with_ellipsis",
			width:    12,
			colWidth: 10,
			maxX:     11,
			item:     fileItem{name: "very-long-file"},
			want:     " very-lon…",
		},
		{
			name:     "truncated_keeps_trailing_indicators",
			width:    16,
			colWidth: 14,
			maxX:     15,
			item:     fileItem{name: "very-long-file-name-here", isExec: true, selected: true},
			want:     " very-long…▸ ✓",
		},
		{
			name:     "narrow_col_without_ellipsis",
			width:    6,
			colWidth: 3,
			maxX:     5,
			item:     fileItem{name: "abcdef"},
			want:     " ab",
		},
		{
			name:     "clipped_at_maxX",
			width:    8,
			colWidth: 10,
			maxX:     6,
			item:     fileItem{name: "abcdefghij"},
			want:     " abcde",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			buf := newTestBuf(tc.width, 1)
			renderPaneEntry(&buf, 1, 0, tc.colWidth, tc.maxX, tc.item, tc.isSelected)
			if got := cellBufText(buf); got != tc.want {
				t.Fatalf("entry mismatch:\ngot:  %q\nwant: %q", got, tc.want)
			}
		})
	}
}

func TestRenderPaneEntry_IndicatorColors(t *testing.T) {
	item := fileItem{name: "run.sh", isExec: true, selected: true}

	buf := newTestBuf(14, 1)
	renderPaneEntry(&buf, 1, 0, 12, 13, item, false)
	if got := buf.Get(7, 0).Style.Foreground(); got != colorMutedGreen {
		t.Fatalf("unselected exec indicator fg = 0x%06X, want 0x%06X", got, colorMutedGreen)
	}
	if got := buf.Get(9, 0).Style.Foreground(); got != colorMutedYellow {
		t.Fatalf("unselected marked indicator fg = 0x%06X, want 0x%06X", got, colorMutedYellow)
	}

	bufSel := newTestBuf(14, 1)
	renderPaneEntry(&bufSel, 1, 0, 12, 13, item, true)
	if got := bufSel.Get(7, 0).Style.Foreground(); got != colorMutedNavy {
		t.Fatalf("selected exec indicator fg = 0x%06X, want 0x%06X", got, colorMutedNavy)
	}
	if got := bufSel.Get(9, 0).Style.Foreground(); got != colorMutedNavy {
		t.Fatalf("selected marked indicator fg = 0x%06X, want 0x%06X", got, colorMutedNavy)
	}
}

func TestRenderPaneFrame_TitlesAndBorders(t *testing.T) {
	tests := []struct {
		name    string
		width   int
		height  int
		title   string
		focused bool
		want    string
	}{
		{
			name:    "blank_title_falls_back_to_dot",
			width:   12,
			height:  3,
			title:   "   ",
			focused: false,
			want: strings.Join([]string{
				"┌─── . ────┐",
				"│          │",
				"└──────────┘",
			}, "\n"),
		},
		{
			name:    "overlong_title_truncated",
			width:   14,
			height:  3,
			title:   "very-long-directory-name",
			focused: true,
			want: strings.Join([]string{
				"┌ very-long ─┐",
				"│            │",
				"└────────────┘",
			}, "\n"),
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			buf := NewCellBuf(tc.width, tc.height)
			renderPaneFrame(&buf, tc.width, tc.height, tc.title, tc.focused)
			if got := cellBufText(buf); got != tc.want {
				t.Fatalf("frame mismatch:\ngot:\n%s\n\nwant:\n%s", got, tc.want)
			}
		})
	}
}

func TestRenderPaneTotal_States(t *testing.T) {
	printer := message.NewPrinter(language.English)
	items := []fileItem{
		{name: "..", isDir: true},
		{name: "dir", isDir: true, size: 999},
		{name: "a.txt", size: 1000},
		{name: "b.txt", size: 234},
	}

	tests := []struct {
		name         string
		width        int
		statsDone    bool
		hasLastTotal bool
		lastTotal    uint64
		want         string
	}{
		{
			name:      "completed_totals",
			width:     22,
			statsDone: true,
			want:      "    [3]──1,234b",
		},
		{
			name:         "loading_uses_retained_total",
			width:        22,
			statsDone:    false,
			hasLastTotal: true,
			lastTotal:    512,
			want:         "    [3]──512b",
		},
		{
			name:      "clipped_by_width",
			width:     12,
			statsDone: true,
			want:      "    [3]──1,",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			buf := newTestBuf(tc.width, 1)
			renderPaneTotal(&buf, tc.width, 1, items, tc.statsDone, tc.hasLastTotal, tc.lastTotal, printer)
			if got := cellBufText(buf); got != tc.want {
				t.Fatalf("total mismatch:\ngot:  %q\nwant: %q", got, tc.want)
			}
		})
	}
}

func TestRenderPaneSearch_CaretAndClipping(t *testing.T) {
	tests := []struct {
		name        string
		width       int
		searchText  string
		searchPos   int
		searchMatch bool
		want        string
	}{
		{
			name:        "caret_at_start",
			width:       14,
			searchText:  "abc",
			searchPos:   0,
			searchMatch: true,
			want:        strings.Join([]string{"", "       [|abc]"}, "\n"),
		},
		{
			name:        "caret_in_middle",
			width:       14,
			searchText:  "abc",
			searchPos:   1,
			searchMatch: false,
			want:        strings.Join([]string{"", "       [a|bc]"}, "\n"),
		},
		{
			name:        "caret_at_end",
			width:       14,
			searchText:  "abc",
			searchPos:   3,
			searchMatch: true,
			want:        strings.Join([]string{"", "       [abc|]"}, "\n"),
		},
		{
			name:        "clipped_long_query",
			width:       10,
			searchText:  "abcdefghij",
			searchPos:   10,
			searchMatch: true,
			want:        strings.Join([]string{"", "  [abcde]"}, "\n"),
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			buf := newTestBuf(tc.width, 2)
			renderPaneSearch(&buf, tc.width, 2, []rune(tc.searchText), tc.searchPos, tc.searchMatch)
			if got := cellBufText(buf); got != tc.want {
				t.Fatalf("search mismatch:\ngot:\n%s\n\nwant:\n%s", got, tc.want)
			}
		})
	}
}

func TestPaneGridMetrics_DynamicColumnWidth(t *testing.T) {
	tests := []struct {
		name        string
		width       int
		items       []fileItem
		wantDesired int
		wantCols    int
		wantColW    int
	}{
		{
			name:        "short_entries_use_base_width",
			width:       56, // innerW = 54 -> 54 / 18 = 3
			items:       []fileItem{{name: "short.txt"}, {name: "a"}},
			wantDesired: baseDesiredColWidth,
			wantCols:    3,
			wantColW:    18,
		},
		{
			name:        "medium_entry_raises_desired_width",
			width:       56, // innerW = 54 -> needed 24 + 1 = 25 -> 54 / 25 = 2 -> colW 27
			items:       []fileItem{{name: "very-long-file-name-here"}},
			wantDesired: 25,
			wantCols:    2,
			wantColW:    27,
		},
		{
			name:        "very_long_entry_caps_at_max",
			width:       66, // innerW = 64 -> capped at 32 -> 64 / 32 = 2 -> colW 32
			items:       []fileItem{{name: strings.Repeat("x", 50)}},
			wantDesired: maxDesiredColWidth,
			wantCols:    2,
			wantColW:    32,
		},
		{
			name:        "indicators_do_not_extend_desired_width",
			width:       40, // innerW = 38 -> 18 + 1 = 19 -> 38 / 19 = 2 -> colW 19
			items:       []fileItem{{name: strings.Repeat("a", 18), isExec: true, selected: true}},
			wantDesired: 19,
			wantCols:    2,
			wantColW:    19,
		},
		{
			name:        "parent_dir_ignores_indicator_width",
			width:       38, // innerW = 36 -> 36 / 18 = 2
			items:       []fileItem{{name: "..", isDir: true, isExec: true, selected: true}},
			wantDesired: baseDesiredColWidth,
			wantCols:    2,
			wantColW:    18,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := desiredColWidthForItems(tc.items); got != tc.wantDesired {
				t.Fatalf("desiredColWidthForItems = %d, want %d", got, tc.wantDesired)
			}
			grid := paneGridMetrics(tc.width, 10, tc.items)
			if grid.numCols != tc.wantCols || grid.colWidth != tc.wantColW {
				t.Fatalf("paneGridMetrics = %+v, want numCols=%d colWidth=%d", grid, tc.wantCols, tc.wantColW)
			}
		})
	}
}

func TestRenderPaneSelectedTotals_AlignmentAndColors(t *testing.T) {
	printer := message.NewPrinter(language.English)
	items := make([]fileItem, 0, 182)
	items = append(items, fileItem{name: "..", isDir: true, selected: true})
	items = append(items, fileItem{name: "dir", isDir: true, selected: true, size: 999999})
	items = append(items, fileItem{name: "a.bin", selected: true, size: 60000})
	items = append(items, fileItem{name: "b.bin", selected: true, size: 8025})
	// 178 remaining files summing to 725,140,000 -> total 725,208,025 across 181 non-".." entries (180 files + 1 dir).
	for i := 0; i < 177; i++ {
		items = append(items, fileItem{name: "f", size: 4000000})
	}
	items = append(items, fileItem{name: "last", size: 17140000})

	buf := renderFilePane(paneRenderState{
		Title:         "sel",
		Width:         28,
		Height:        6,
		Focused:       true,
		Items:         items,
		SelectedIdx:   0,
		StatsDone:     true,
		NumberPrinter: printer,
	})

	lines := strings.Split(cellBufText(buf), "\n")
	wantSep := "├───✓─[3]───────68,025b────┤"
	wantBot := "└───[181]──725,208,025b────┘"
	if lines[3] != wantSep {
		t.Fatalf("separator mismatch:\ngot:  %q\nwant: %q", lines[3], wantSep)
	}
	if lines[5] != wantBot {
		t.Fatalf("bottom mismatch:\ngot:  %q\nwant: %q", lines[5], wantBot)
	}
	// '✓' at col 4, count digit '2' at col 7, size digits '68,025' at cols 16..21 (skip comma at 18) should be gold yellow.
	for _, col := range []int{4, 7, 16, 17, 19, 20, 21} {
		if got := buf.Get(col, 3).Style.Foreground(); got != colorYellow {
			t.Fatalf("separator col %d (%q) fg = 0x%06X, want colorYellow 0x%06X", col, buf.Get(col, 3).Grapheme, got, colorYellow)
		}
	}
	// Brackets, comma, and unit suffix 'b' remain gray.
	for _, col := range []int{5, 6, 8, 18, 22} {
		if got := buf.Get(col, 3).Style.Foreground(); got != colorGray {
			t.Fatalf("separator col %d (%q) fg = 0x%06X, want colorGray 0x%06X", col, buf.Get(col, 3).Grapheme, got, colorGray)
		}
	}
}

func TestRenderPaneTotals_OmitsSizeWithoutFiles(t *testing.T) {
	printer := message.NewPrinter(language.English)
	items := []fileItem{
		{name: "..", isDir: true, metaLoaded: true, mode: os.ModeDir | 0o755},
		{name: "subdir", isDir: true, selected: true, metaLoaded: true, mode: os.ModeDir | 0o755},
	}

	buf := renderFilePane(paneRenderState{
		Title:         "dirs",
		Width:         24,
		Height:        6,
		Focused:       true,
		Items:         items,
		SelectedIdx:   1,
		StatsDone:     true,
		NumberPrinter: printer,
	})

	lines := strings.Split(cellBufText(buf), "\n")
	wantSep := "├─✓─[1]────────────────┤"
	wantBot := "└───[1]────────────────┘"
	if lines[3] != wantSep {
		t.Fatalf("separator mismatch:\ngot:  %q\nwant: %q", lines[3], wantSep)
	}
	if lines[5] != wantBot {
		t.Fatalf("bottom mismatch:\ngot:  %q\nwant: %q", lines[5], wantBot)
	}
}

func TestRenderPaneSelectedDetails_TimeAndChunkOmission(t *testing.T) {
	printer := message.NewPrinter(language.English)
	ts := time.Date(2026, 12, 19, 14, 30, 45, 0, time.Local)
	items := []fileItem{
		{
			name:       ".gitattributes",
			size:       25,
			mode:       0o644,
			modTime:    ts,
			metaLoaded: true,
		},
	}

	tests := []struct {
		name  string
		width int
		want  string
	}{
		{
			name:  "all_chunks_fit",
			width: 58,
			want:  "│.gitattributes  [H] -rw-r--r--  12/19/2026 14:30:45  25b│",
		},
		{
			name:  "drops_attrs_keeps_time_and_size",
			width: 36,
			want:  "│.gitattr  12/19/2026 14:30:45  25b│",
		},
		{
			name:  "drops_attrs_and_time_keeps_size",
			width: 20,
			want:  "│.gitattributes 25b│",
		},
		{
			name:  "drops_all_chunks_shows_name_only",
			width: 6,
			want:  "│.gi │",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			buf := renderFilePane(paneRenderState{
				Title:         "t",
				Width:         tc.width,
				Height:        5,
				Focused:       true,
				Items:         items,
				SelectedIdx:   0,
				StatsDone:     true,
				NumberPrinter: printer,
				LocaleTag:     language.AmericanEnglish,
			})
			lines := strings.Split(cellBufText(buf), "\n")
			if lines[3] != tc.want {
				t.Fatalf("detail mismatch (width=%d):\ngot:  %q\nwant: %q", tc.width, lines[3], tc.want)
			}
		})
	}
}

func TestFileTimeHighlightFlags(t *testing.T) {
	now := time.Date(2026, 12, 19, 14, 30, 45, 0, time.Local)
	tests := []struct {
		name                 string
		ts                   time.Time
		wantY, wantMo, wantD bool
		wantH, wantMi, wantS bool
	}{
		{
			name:   "same_hour_under_4min_highlights_min_sec",
			ts:     time.Date(2026, 12, 19, 14, 28, 10, 0, time.Local),
			wantMi: true, wantS: true,
		},
		{
			name:   "same_hour_over_4min_highlights_min_only",
			ts:     time.Date(2026, 12, 19, 14, 20, 0, 0, time.Local),
			wantMi: true,
		},
		{
			name:  "same_day_different_hour_highlights_hour_min",
			ts:    time.Date(2026, 12, 19, 10, 15, 0, 0, time.Local),
			wantH: true, wantMi: true,
		},
		{
			name:  "prev_day_within_25h_highlights_day_hour_min",
			ts:    time.Date(2026, 12, 18, 14, 0, 0, 0, time.Local),
			wantD: true, wantH: true, wantMi: true,
		},
		{
			name:  "same_month_over_25h_highlights_day_only",
			ts:    time.Date(2026, 12, 10, 12, 0, 0, 0, time.Local),
			wantD: true,
		},
		{
			name:   "same_year_diff_month_highlights_month_day",
			ts:     time.Date(2026, 10, 10, 12, 0, 0, 0, time.Local),
			wantMo: true, wantD: true,
		},
		{
			name:  "diff_year_highlights_full_date_no_time",
			ts:    time.Date(2025, 12, 19, 14, 30, 45, 0, time.Local),
			wantY: true, wantMo: true, wantD: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			y, mo, d, h, mi, s := fileTimeHighlightFlags(tc.ts, now)
			if y != tc.wantY || mo != tc.wantMo || d != tc.wantD || h != tc.wantH || mi != tc.wantMi || s != tc.wantS {
				t.Fatalf("flags = (Y=%v Mo=%v D=%v H=%v Mi=%v S=%v), want (Y=%v Mo=%v D=%v H=%v Mi=%v S=%v)",
					y, mo, d, h, mi, s, tc.wantY, tc.wantMo, tc.wantD, tc.wantH, tc.wantMi, tc.wantS)
			}
		})
	}
}
