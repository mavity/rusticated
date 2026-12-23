package gitcore

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	git "github.com/go-git/go-git/v5"
	"github.com/go-git/go-git/v5/plumbing"
	"github.com/go-git/go-git/v5/plumbing/object"
	"github.com/mavity/rusticated/kabibi/usermount"
)

func initTestRepoWithBranches(t *testing.T) (string, *Repository, map[string]plumbing.Hash) {
	t.Helper()
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}

	baseTime := time.Date(2026, 12, 10, 10, 0, 0, 0, time.UTC)
	commit := func(file, content, msg string, when time.Time) plumbing.Hash {
		t.Helper()
		full := filepath.Join(dir, file)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatalf("MkdirAll: %v", err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if _, err := wt.Add(file); err != nil {
			t.Fatalf("Add: %v", err)
		}
		h, err := wt.Commit(msg, &git.CommitOptions{
			Author: &object.Signature{Name: "Test", Email: "test@example.com", When: when},
		})
		if err != nil {
			t.Fatalf("Commit: %v", err)
		}
		return h
	}

	hashes := make(map[string]plumbing.Hash)
	hashes["root"] = commit("README.md", "hello\n", "Initial commit", baseTime)
	hashes["c1"] = commit("sub/a.txt", "alpha\n", "Add a.txt", baseTime.Add(time.Hour))

	// Create side branch from c1.
	if err := wt.Checkout(&git.CheckoutOptions{
		Branch: plumbing.NewBranchReferenceName("feat/side"),
		Create: true,
		Hash:   hashes["c1"],
	}); err != nil {
		t.Fatalf("Checkout side: %v", err)
	}
	hashes["side"] = commit("side.txt", "side content\n", "Side commit", baseTime.Add(2*time.Hour))

	// Back to master/main default branch and commit independent tip.
	headRef, _ := r.Reference(plumbing.NewBranchReferenceName("master"), true)
	mainBranch := plumbing.NewBranchReferenceName("master")
	if headRef == nil {
		mainBranch = plumbing.NewBranchReferenceName("main")
	}
	if err := wt.Checkout(&git.CheckoutOptions{Branch: mainBranch}); err != nil {
		t.Fatalf("Checkout main: %v", err)
	}
	hashes["main"] = commit("main.txt", "main content\n", "Main commit", baseTime.Add(3*time.Hour))

	// Leave one untracked file so Working tree row appears.
	if err := os.WriteFile(filepath.Join(dir, "dirty.txt"), []byte("dirty\n"), 0o644); err != nil {
		t.Fatalf("WriteFile dirty: %v", err)
	}

	repo, err := Open(dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	return dir, repo, hashes
}

func TestGraphWalkerIncrementalAndIndependentTips(t *testing.T) {
	dir, _, hashes := initTestRepoWithBranches(t)

	badge, ok := RepoBadge(dir)
	if !ok {
		t.Fatal("expected RepoBadge to succeed")
	}
	if badge.Branch == "" {
		t.Fatal("expected non-empty branch name")
	}

	walker, err := OpenGraphWalker(dir)
	if err != nil {
		t.Fatalf("OpenGraphWalker: %v", err)
	}

	// Page 2 rows at a time to exercise incremental loading.
	var rows []GraphRow
	for walker.HasMore() {
		page := walker.LoadNext(2)
		if len(page) == 0 {
			break
		}
		rows = append(rows, page...)
	}

	if len(rows) != 4 {
		t.Fatalf("got %d rows (want 4 commits)", len(rows))
	}
	if rows[0].Hash != hashes["main"].String() || !rows[0].IsHead {
		t.Fatalf("expected HEAD main commit first, got %+v", rows[0])
	}
	if rows[1].Hash != hashes["side"].String() {
		t.Fatalf("expected side commit second, got %+v", rows[1])
	}
	if rows[1].Glyph == GlyphOffshootTop {
		t.Fatalf("independent branch tip must not render fake merge glyph ├─┮, got %q", rows[1].Prefix)
	}
	if rows[3].Glyph != GlyphRoot || rows[3].Hash != hashes["root"].String() {
		t.Fatalf("expected root commit last with GlyphRoot, got %+v", rows[3])
	}
	if rows[0].DateHeader == "" {
		t.Fatal("expected first commit row to carry DateHeader")
	}

	detail, err := walker.Detail(rows[1])
	if err != nil {
		t.Fatalf("Detail(side): %v", err)
	}
	if len(detail.Files) != 1 || detail.Files[0].Path != "side.txt" || detail.Files[0].Status != 'A' {
		t.Fatalf("unexpected detail files: %+v", detail.Files)
	}
}

func TestTreeFSUsermountAndNativeHelpers(t *testing.T) {
	_, repo, hashes := initTestRepoWithBranches(t)

	tfs, err := OpenTreeFS(repo, hashes["side"].String())
	if err != nil {
		t.Fatalf("OpenTreeFS: %v", err)
	}

	st, errno := tfs.Stat("sub/a.txt", 0)
	if errno != 0 || st.Kind != usermount.StatKindFile || st.Size != uint64(len("alpha\n")) {
		t.Fatalf("Stat(sub/a.txt) = %+v, errno=%d", st, errno)
	}

	fid, kind, errno := tfs.Open("side.txt", 0)
	if errno != 0 || kind != usermount.StatKindFile {
		t.Fatalf("Open(side.txt) = fid=%d kind=%d errno=%d", fid, kind, errno)
	}
	data, errno := tfs.Read(fid, 0, 1024)
	if errno != 0 || string(data) != "side content\n" {
		t.Fatalf("Read(side.txt) = %q, errno=%d", string(data), errno)
	}
	tfs.Close(fid)

	// Read-only enforcement.
	if _, errno := tfs.Write(1, 0, []byte("x")); errno != usermount.ErrROFS {
		t.Fatalf("Write errno = %d, want ErrROFS", errno)
	}
	if errno := tfs.Mkdir("newdir", 0o755); errno != usermount.ErrROFS {
		t.Fatalf("Mkdir errno = %d, want ErrROFS", errno)
	}

	// Native helpers.
	entries, err := tfs.ListDir("")
	if err != nil {
		t.Fatalf("ListDir root: %v", err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name)
	}
	joined := strings.Join(names, ",")
	if !strings.Contains(joined, "README.md") || !strings.Contains(joined, "side.txt") || !strings.Contains(joined, "sub") {
		t.Fatalf("unexpected root entries: %s", joined)
	}
	if strings.Contains(joined, "main.txt") {
		t.Fatalf("side commit snapshot must not contain main.txt: %s", joined)
	}

	raw, err := tfs.ReadFile("sub/a.txt")
	if err != nil || string(raw) != "alpha\n" {
		t.Fatalf("ReadFile(sub/a.txt) = %q, err=%v", string(raw), err)
	}
}

func TestTreeFSChangeStatusDirsAndFiles(t *testing.T) {
	dir := t.TempDir()
	r, err := git.PlainInit(dir, false)
	if err != nil {
		t.Fatalf("PlainInit: %v", err)
	}
	wt, err := r.Worktree()
	if err != nil {
		t.Fatalf("Worktree: %v", err)
	}
	when := time.Date(2026, 12, 12, 12, 0, 0, 0, time.UTC)
	commit := func(msg string) plumbing.Hash {
		t.Helper()
		h, err := wt.Commit(msg, &git.CommitOptions{
			Author: &object.Signature{Name: "Test", Email: "t@e.com", When: when},
		})
		if err != nil {
			t.Fatalf("Commit: %v", err)
		}
		when = when.Add(time.Minute)
		return h
	}
	write := func(rel, data string) {
		t.Helper()
		full := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatalf("MkdirAll: %v", err)
		}
		if err := os.WriteFile(full, []byte(data), 0o644); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if _, err := wt.Add(rel); err != nil {
			t.Fatalf("Add: %v", err)
		}
	}

	write("existing/keep.txt", "keep\n")
	write("olddir/moved.txt", "same-exact-content-for-rename-detection\n")
	commit("base")

	// 1. Modify existing file inside existing dir -> file M, dir M
	write("existing/keep.txt", "keep-modified\n")
	// 2. Add new file inside brand new dir -> file A, dir A
	write("newdir/fresh.txt", "fresh\n")
	// 3. Rename olddir/moved.txt -> renameddir/moved.txt (olddir removed) -> file R, dir R
	write("renameddir/moved.txt", "same-exact-content-for-rename-detection\n")
	if _, err := wt.Remove("olddir/moved.txt"); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	h2 := commit("changes")

	repo, err := Open(dir)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	tfs, err := OpenTreeFS(repo, h2.String())
	if err != nil {
		t.Fatalf("OpenTreeFS: %v", err)
	}

	cases := map[string]byte{
		"existing/keep.txt":    'M',
		"existing":             'M',
		"newdir/fresh.txt":     'A',
		"newdir":               'A',
		"renameddir/moved.txt": 'R',
		"renameddir":           'R',
	}
	for p, want := range cases {
		if got := tfs.ChangeStatus(p); got != want {
			t.Errorf("ChangeStatus(%q) = %q, want %q", p, got, want)
		}
	}
}

func TestBuildCommitPrefixCells_AllIntersectionsAndBridges(t *testing.T) {
	lane := func(c int) *laneState { return &laneState{colorIdx: c} }
	tests := []struct {
		name            string
		before          []*laneState
		col             int
		commitColor     int
		bridgeFrom      int
		bridgeFromColor int
		hasUp           bool
		hasDown         bool
		isMerge         bool
		wantGlyph       GraphGlyph
		wantPrefix      string
		wantBlends      []float64 // checked for bridge cells when non-nil
	}{
		{"single_root_tip", nil, 0, 0, -1, 0, false, false, false, GlyphRoot, "─", nil},
		{"root_continuing", []*laneState{lane(0)}, 0, 0, -1, 0, true, false, false, GlyphRoot, "╰", nil},
		{"regular_tip", nil, 0, 0, -1, 0, false, true, false, GlyphRegular, "┍", nil},
		{"merge_tip", nil, 0, 0, -1, 0, false, true, true, GlyphMerge, "╒", nil},
		{"regular_continuing", []*laneState{lane(0)}, 0, 0, -1, 0, true, true, false, GlyphRegular, "┝", nil},
		{"merge_continuing", []*laneState{lane(0)}, 0, 0, -1, 0, true, true, true, GlyphMerge, "╞", nil},
		{"side_tip_no_up", []*laneState{lane(0)}, 1, 2, -1, 0, false, true, false, GlyphRegular, "│ ┍", nil},
		{"side_merge_tip_no_up", []*laneState{lane(0)}, 1, 2, -1, 0, false, true, true, GlyphMerge, "│ ╒", nil},
		{"side_with_nil_gap", []*laneState{lane(0), nil}, 2, 3, -1, 0, true, true, false, GlyphRegular, "│   ┝", nil},
		{"offshoot_single", []*laneState{lane(0), lane(1)}, 1, 1, 0, 0, false, false, false, GlyphOffshootSingle, "┝━━", []float64{0, 0.5, 1}},
		{"offshoot_top", []*laneState{lane(0), lane(1)}, 1, 1, 0, 0, false, true, false, GlyphOffshootTop, "┝━┯", []float64{0, 0.5, 1}},
		{"offshoot_bottom", []*laneState{lane(0), lane(1)}, 1, 1, 0, 0, true, false, false, GlyphOffshootBottom, "┝━┷", []float64{0, 0.5, 1}},
		{"wide_bridge_col3_from1", []*laneState{lane(0), lane(1), nil, lane(2)}, 3, 2, 1, 1, false, true, false, GlyphOffshootTop, "│ ┝━━━┯", []float64{0, 0, 0, 0.25, 0.5, 0.75, 1}},
		{"wide_bridge_crosses_active_lane", []*laneState{lane(0), lane(1), lane(2), lane(3)}, 3, 3, 1, 1, false, true, false, GlyphOffshootTop, "│ ┝━┿━┯", []float64{0, 0, 0, 0.25, 0.5, 0.75, 1}},
		{"wide_bridge_inactive_origin", []*laneState{lane(0), nil, lane(2)}, 2, 2, 1, 1, false, true, false, GlyphOffshootTop, "│ ┍━┯", []float64{0, 0, 0, 0.5, 1}},
		{"wide_bridge_skips_nil_gap", []*laneState{lane(0), nil, lane(3), lane(4)}, 3, 4, 2, 3, true, false, false, GlyphOffshootBottom, "│   ┝━┷", []float64{0, 0, 0, 0, 0, 0.5, 1}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			gotGlyph, cells := buildCommitPrefixCells(tc.before, tc.col, tc.commitColor, tc.bridgeFrom, tc.bridgeFromColor, tc.hasUp, tc.hasDown, tc.isMerge)
			gotPrefix := graphCellsString(cells)
			if gotGlyph != tc.wantGlyph {
				t.Errorf("glyph = %v, want %v", gotGlyph, tc.wantGlyph)
			}
			if gotPrefix != tc.wantPrefix {
				t.Errorf("prefix = %q, want %q", gotPrefix, tc.wantPrefix)
			}
			if tc.wantBlends != nil {
				if len(cells) != len(tc.wantBlends) {
					t.Fatalf("len(cells) = %d, want %d", len(cells), len(tc.wantBlends))
				}
				for i, wantT := range tc.wantBlends {
					if cells[i].BlendT != wantT {
						t.Errorf("cells[%d].BlendT = %v, want %v", i, cells[i].BlendT, wantT)
					}
				}
			}
		})
	}
}

func TestBuildActivePipeCells_SkipsJustOpenedAndPreservesGaps(t *testing.T) {
	lanes := []*laneState{
		{colorIdx: 0},
		nil,
		{colorIdx: 3, justOpened: true},
		{colorIdx: 4},
	}
	cells := buildActivePipeCells(lanes)
	got := graphCellsString(cells)
	want := "│     │"
	if got != want {
		t.Fatalf("active pipes = %q, want %q", got, want)
	}
	if cells[0].FromColor != 0 || cells[6].FromColor != 4 {
		t.Fatalf("unexpected colors: first=%d last=%d", cells[0].FromColor, cells[6].FromColor)
	}
	// Trailing justOpened lane must be trimmed from date rails.
	trailing := []*laneState{{colorIdx: 0}, {colorIdx: 2, justOpened: true}}
	if got := graphCellsString(buildActivePipeCells(trailing)); got != "│" {
		t.Fatalf("trailing justOpened pipes = %q, want %q", got, "│")
	}
}

func TestBuildJoinRowCells_SingleMultiCrossingAndOuterRails(t *testing.T) {
	lane := func(c int) *laneState { return &laneState{colorIdx: c} }
	tests := []struct {
		name        string
		before      []*laneState
		col         int
		commitColor int
		converged   []int
		wantPrefix  string
		wantBlends  []float64
	}{
		{"single_adjacent", []*laneState{lane(0), lane(1)}, 0, 0, []int{1}, "┝━┙", []float64{0, 0.5, 0}},
		{"single_with_outer_continuing", []*laneState{lane(0), lane(1), lane(2)}, 0, 0, []int{1}, "┝━┙ │", []float64{0, 0.5, 0, 0, 0}},
		{"crossing_active_lane", []*laneState{lane(0), lane(1), lane(2)}, 0, 0, []int{2}, "┝━┿━┙", []float64{0, 0.25, 0.5, 0.75, 0}},
		{"multi_converge_and_outer", []*laneState{lane(0), lane(1), lane(2), lane(3)}, 0, 0, []int{1, 2}, "┝━┷━┙ │", []float64{0, 0.25, 0, 0.75, 0, 0, 0}},
		{"non_zero_target_col", []*laneState{lane(0), lane(1), lane(2)}, 1, 1, []int{2}, "│ ┝━┙", []float64{0, 0, 0, 0.5, 0}},
		{"inactive_target_col", []*laneState{nil, lane(1)}, 0, 0, []int{1}, "┍━┙", []float64{0, 0.5, 0}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			cells := buildJoinRowCells(tc.before, tc.col, tc.commitColor, tc.converged)
			got := graphCellsString(cells)
			if got != tc.wantPrefix {
				t.Errorf("join prefix = %q, want %q", got, tc.wantPrefix)
			}
			if len(cells) != len(tc.wantBlends) {
				t.Fatalf("len(cells) = %d, want %d", len(cells), len(tc.wantBlends))
			}
			for i, wantT := range tc.wantBlends {
				if cells[i].BlendT != wantT {
					t.Errorf("cells[%d].BlendT = %v, want %v", i, cells[i].BlendT, wantT)
				}
			}
		})
	}
}

func TestGraphWalker_ComplexNetworks(t *testing.T) {
	t.Run("single_commit_repo", func(t *testing.T) {
		dir := t.TempDir()
		r, err := git.PlainInit(dir, false)
		if err != nil {
			t.Fatal(err)
		}
		wt, _ := r.Worktree()
		_ = os.WriteFile(filepath.Join(dir, "a.txt"), []byte("1"), 0o644)
		_, _ = wt.Add("a.txt")
		_, err = wt.Commit("only", &git.CommitOptions{
			Author: &object.Signature{Name: "A", Email: "a@b.c", When: time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)},
		})
		if err != nil {
			t.Fatal(err)
		}
		w, err := OpenGraphWalker(dir)
		if err != nil {
			t.Fatal(err)
		}
		rows := w.LoadNext(10)
		if len(rows) != 1 || rows[0].Prefix != "─" || rows[0].Glyph != GlyphRoot {
			t.Fatalf("got %+v, want single root '─'", rows)
		}
	})

	t.Run("diamond_merge_and_octopus", func(t *testing.T) {
		dir := t.TempDir()
		r, err := git.PlainInit(dir, false)
		if err != nil {
			t.Fatal(err)
		}
		wt, _ := r.Worktree()
		base := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
		commit := func(name, data, msg string, when time.Time, parents ...plumbing.Hash) plumbing.Hash {
			t.Helper()
			_ = os.WriteFile(filepath.Join(dir, name), []byte(data), 0o644)
			_, _ = wt.Add(name)
			h, err := wt.Commit(msg, &git.CommitOptions{
				Author:  &object.Signature{Name: "T", Email: "t@e.com", When: when},
				Parents: parents,
			})
			if err != nil {
				t.Fatalf("commit %s: %v", msg, err)
			}
			return h
		}

		root := commit("root.txt", "r", "root", base)
		main1 := commit("m1.txt", "m1", "main1", base.Add(2*time.Hour), root)
		side1 := commit("s1.txt", "s1", "side1", base.Add(24*time.Hour), root)
		side2 := commit("s2.txt", "s2", "side2", base.Add(48*time.Hour), side1)
		octo := commit("o1.txt", "o1", "octo", base.Add(49*time.Hour), root)
		merge := commit("merge.txt", "mg", "merge", base.Add(72*time.Hour), main1, side2, octo)

		_ = merge
		w, err := OpenGraphWalker(dir)
		if err != nil {
			t.Fatal(err)
		}
		rows := w.LoadNext(20)
		if len(rows) != 6 {
			t.Fatalf("got %d rows, want 6", len(rows))
		}
		// Merge tip must not have an upward line.
		if rows[0].Prefix != "╒" || rows[0].Glyph != GlyphMerge {
			t.Fatalf("merge tip = (%v, %q), want (GlyphMerge, '╒')", rows[0].Glyph, rows[0].Prefix)
		}
		// Every row's PrefixCells and DateHeaderCells must stay aligned with their string forms.
		for i, row := range rows {
			if got := graphCellsString(row.PrefixCells); got != row.Prefix {
				t.Errorf("row %d PrefixCells=%q != Prefix=%q", i, got, row.Prefix)
			}
			if got := graphCellsString(row.DateHeaderCells); got != row.DateHeaderPrefix {
				t.Errorf("row %d DateHeaderCells=%q != DateHeaderPrefix=%q", i, got, row.DateHeaderPrefix)
			}
		}
		// Side branch commits must use non-zero colors distinct from main trunk.
		seenSideColors := map[int]bool{}
		for _, row := range rows {
			if row.Col > 0 {
				if row.ColorIdx == 0 {
					t.Errorf("side commit %s got main colorIdx 0", row.Subject)
				}
				seenSideColors[row.ColorIdx] = true
			}
		}
		if len(seenSideColors) < 2 {
			t.Errorf("expected at least 2 distinct side branch colors for octopus merge, got %v", seenSideColors)
		}
		// Root commit must close cleanly.
		last := rows[len(rows)-1]
		if last.Hash != root.String() || last.Glyph != GlyphRoot {
			t.Fatalf("last row = %+v, want root", last)
		}
	})

	t.Run("fork_into_deeper_trunk_parent_closes_on_founding_commit", func(t *testing.T) {
		dir := t.TempDir()
		r, err := git.PlainInit(dir, false)
		if err != nil {
			t.Fatal(err)
		}
		wt, _ := r.Worktree()
		base := time.Date(2026, 11, 20, 10, 0, 0, 0, time.UTC)
		commit := func(name, data, msg string, when time.Time, parents ...plumbing.Hash) plumbing.Hash {
			t.Helper()
			_ = os.WriteFile(filepath.Join(dir, name), []byte(data), 0o644)
			_, _ = wt.Add(name)
			h, err := wt.Commit(msg, &git.CommitOptions{
				Author:  &object.Signature{Name: "T", Email: "t@e.com", When: when},
				Parents: parents,
			})
			if err != nil {
				t.Fatalf("commit %s: %v", msg, err)
			}
			return h
		}

		// Trunk: c0 <- c1 <- c2 <- c3 (c3 newest on lane 0)
		// Side tip: side (between c2 and c3) forks directly from c0 (2 commits down trunk).
		c0 := commit("a.txt", "0", "c0", base)
		c1 := commit("b.txt", "1", "c1", base.Add(24*time.Hour), c0)
		c2 := commit("c.txt", "2", "c2", base.Add(48*time.Hour), c1)
		side := commit("s.txt", "s", "side", base.Add(72*time.Hour), c0)
		c3 := commit("d.txt", "3", "c3", base.Add(96*time.Hour), c2)
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("master"), c3)); err != nil {
			t.Fatal(err)
		}
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("side"), side)); err != nil {
			t.Fatal(err)
		}

		w, err := OpenGraphWalker(dir)
		if err != nil {
			t.Fatal(err)
		}
		rows := w.LoadNext(20)
		byHash := make(map[string]GraphRow, len(rows))
		for _, row := range rows {
			byHash[row.Hash] = row
		}
		// Without fake lookahead, side opens its own lane at col 1 and stays honest
		// until c0 is reached; trunk commits remain clean on lane 0 and c0 closes as '╰'.
		if got := byHash[side.String()].Prefix; got != "│ ┍" {
			t.Fatalf("side prefix = %q, want '│ ┍'", got)
		}
		if got := byHash[c2.String()].Prefix; got != "┝" {
			t.Fatalf("c2 prefix = %q, want '┝'", got)
		}
		if got := byHash[c1.String()].Prefix; got != "┝" {
			t.Fatalf("c1 prefix = %q, want '┝'", got)
		}
		if got := byHash[c0.String()].Prefix; got != "╰" {
			t.Fatalf("c0 prefix = %q, want '╰'", got)
		}
		if got := byHash[c0.String()].JoinRowPrefix; got != "┝━┙" {
			t.Fatalf("c0 JoinRowPrefix = %q, want '┝━┙'", got)
		}
		if len(w.lanes) != 0 {
			t.Fatalf("expected all lanes closed after root, still open: %d", len(w.lanes))
		}
	})

	t.Run("two_side_branches_forking_same_trunk_parent", func(t *testing.T) {
		dir := t.TempDir()
		r, err := git.PlainInit(dir, false)
		if err != nil {
			t.Fatal(err)
		}
		wt, _ := r.Worktree()
		base := time.Date(2026, 11, 25, 10, 0, 0, 0, time.UTC)
		commit := func(name, data, msg string, when time.Time, parents ...plumbing.Hash) plumbing.Hash {
			t.Helper()
			_ = os.WriteFile(filepath.Join(dir, name), []byte(data), 0o644)
			_, _ = wt.Add(name)
			h, err := wt.Commit(msg, &git.CommitOptions{
				Author:  &object.Signature{Name: "T", Email: "t@e.com", When: when},
				Parents: parents,
			})
			if err != nil {
				t.Fatalf("commit %s: %v", msg, err)
			}
			return h
		}

		c0 := commit("a.txt", "0", "c0", base)
		b1a := commit("b1a.txt", "1", "b1a", base.Add(1*time.Hour), c0)
		b1b := commit("b1b.txt", "2", "b1b", base.Add(2*time.Hour), b1a)
		b2a := commit("b2a.txt", "3", "b2a", base.Add(25*time.Hour), c0)
		b2b := commit("b2b.txt", "4", "b2b", base.Add(26*time.Hour), b2a)
		c1 := commit("c1.txt", "5", "c1", base.Add(48*time.Hour), c0)
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("master"), c1)); err != nil {
			t.Fatal(err)
		}
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("br1"), b1b)); err != nil {
			t.Fatal(err)
		}
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("br2"), b2b)); err != nil {
			t.Fatal(err)
		}

		w, err := OpenGraphWalker(dir)
		if err != nil {
			t.Fatal(err)
		}
		rows := w.LoadNext(20)
		byHash := make(map[string]GraphRow, len(rows))
		for _, row := range rows {
			byHash[row.Hash] = row
		}
		if got := byHash[b2b.String()].Prefix; got != "│ ┍" {
			t.Fatalf("b2b prefix = %q, want '│ ┍'", got)
		}
		if got := byHash[b2a.String()].Prefix; got != "┝━┷" {
			t.Fatalf("b2a prefix = %q, want '┝━┷'", got)
		}
		if got := byHash[b1b.String()].Prefix; got != "│ ┍" {
			t.Fatalf("b1b prefix = %q, want '│ ┍'", got)
		}
		if got := byHash[b1a.String()].Prefix; got != "┝━┷" {
			t.Fatalf("b1a prefix = %q, want '┝━┷'", got)
		}
		if got := byHash[c0.String()].Prefix; got != "╰" {
			t.Fatalf("c0 prefix = %q, want '╰'", got)
		}
	})

	t.Run("tagged_ancestor_on_same_first_parent_chain_does_not_shatter_into_offshoots", func(t *testing.T) {
		dir := t.TempDir()
		r, err := git.PlainInit(dir, false)
		if err != nil {
			t.Fatal(err)
		}
		wt, _ := r.Worktree()
		base := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
		commit := func(name, data, msg string, when time.Time, parents ...plumbing.Hash) plumbing.Hash {
			t.Helper()
			_ = os.WriteFile(filepath.Join(dir, name), []byte(data), 0o644)
			_, _ = wt.Add(name)
			h, err := wt.Commit(msg, &git.CommitOptions{
				Author:  &object.Signature{Name: "T", Email: "t@e.com", When: when},
				Parents: parents,
			})
			if err != nil {
				t.Fatalf("commit %s: %v", msg, err)
			}
			return h
		}

		// Linear chain where an older commit has a skewed/newer timestamp than its child,
		// so it pops via a tag ref while lane 0 is still ahead of it on the same chain.
		c0 := commit("0.txt", "0", "c0", base)
		c1 := commit("1.txt", "1", "c1", base.Add(1*time.Hour), c0)
		c2 := commit("2.txt", "2", "c2", base.Add(5*time.Hour), c1) // tagged, newer timestamp than c3
		c3 := commit("3.txt", "3", "c3", base.Add(2*time.Hour), c2)
		c4 := commit("4.txt", "4", "c4", base.Add(6*time.Hour), c3)
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("master"), c4)); err != nil {
			t.Fatal(err)
		}
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewTagReferenceName("v1"), c2)); err != nil {
			t.Fatal(err)
		}

		w, err := OpenGraphWalker(dir)
		if err != nil {
			t.Fatal(err)
		}
		rows := w.LoadNext(20)
		if len(rows) != 5 {
			t.Fatalf("got %d rows, want 5", len(rows))
		}
		wantOrder := []plumbing.Hash{c4, c3, c2, c1, c0}
		for i, want := range wantOrder {
			if rows[i].Hash != want.String() {
				t.Fatalf("row %d = %s (%s), want %s (strict topological order)", i, rows[i].Subject, rows[i].ShortHash, want.String()[:7])
			}
			if rows[i].Col != 0 {
				t.Fatalf("row %d (%s) col = %d, want 0", i, rows[i].Subject, rows[i].Col)
			}
		}
		if len(w.lanes) != 0 {
			t.Fatalf("expected 0 zombie lanes after walking linear chain, got %d", len(w.lanes))
		}
	})

	t.Run("older_head_retains_lane_0_and_rebased_author_dates_stay_topological", func(t *testing.T) {
		dir := t.TempDir()
		r, err := git.PlainInit(dir, false)
		if err != nil {
			t.Fatal(err)
		}
		wt, _ := r.Worktree()
		base := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
		commitWithSigs := func(name, data, msg string, authorWhen, committerWhen time.Time, parents ...plumbing.Hash) plumbing.Hash {
			t.Helper()
			_ = os.WriteFile(filepath.Join(dir, name), []byte(data), 0o644)
			_, _ = wt.Add(name)
			h, err := wt.Commit(msg, &git.CommitOptions{
				Author:    &object.Signature{Name: "T", Email: "t@e.com", When: authorWhen},
				Committer: &object.Signature{Name: "T", Email: "t@e.com", When: committerWhen},
				Parents:   parents,
			})
			if err != nil {
				t.Fatalf("commit %s: %v", msg, err)
			}
			return h
		}

		// Rebased commit on HEAD: Author.When is OLDER than parent, Committer.When is NEWER.
		// Feature branch has an even newer Committer.When than HEAD.
		root := commitWithSigs("r.txt", "r", "root", base.Add(24*time.Hour), base)
		head := commitWithSigs("h.txt", "h", "head-rebased", base, base.Add(2*time.Hour), root)
		feat := commitWithSigs("f.txt", "f", "feat-newer", base.Add(48*time.Hour), base.Add(48*time.Hour), root)
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("master"), head)); err != nil {
			t.Fatal(err)
		}
		if err := r.Storer.SetReference(plumbing.NewHashReference(plumbing.NewBranchReferenceName("feat"), feat)); err != nil {
			t.Fatal(err)
		}

		w, err := OpenGraphWalker(dir)
		if err != nil {
			t.Fatal(err)
		}
		rows := w.LoadNext(20)
		if len(rows) != 3 {
			t.Fatalf("got %d rows, want 3", len(rows))
		}
		// feat pops first on lane 1 (colored) with no phantom lane-0 pipe above HEAD.
		if rows[0].Hash != feat.String() || rows[0].Col != 1 || rows[0].ColorIdx == 0 || rows[0].Prefix != "  ┍" {
			t.Fatalf("feat row = %+v, want col=1 colored prefix='  ┍'", rows[0])
		}
		// HEAD retains lane 0 (colorIdx=0) and pops BEFORE root despite older Author.When.
		if rows[1].Hash != head.String() || rows[1].Col != 0 || rows[1].ColorIdx != 0 || rows[1].Prefix != "┍" {
			t.Fatalf("head row = %+v, want col=0 colorIdx=0 prefix='┍'", rows[1])
		}
		if rows[2].Hash != root.String() || rows[2].Col != 0 || rows[2].Prefix != "╰" {
			t.Fatalf("root row = %+v, want col=0 prefix='╰'", rows[2])
		}
		if len(w.lanes) != 0 {
			t.Fatalf("expected 0 zombie lanes, got %d", len(w.lanes))
		}
	})
}
