package app

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/mavity/rusticated/kabibi/gitcore"
	"github.com/mavity/rusticated/kabibi/ui/dialog"
	"github.com/mavity/rusticated/kabibi/ui/editor"
	"github.com/mavity/rusticated/kabibi/ui/filemanager"
)

func (w *AppWidget) wireGitPaneCallbacks(pane *filemanager.FilePaneWidget, side int) {
	if pane == nil {
		return
	}
	pane.OnEnterGit = func(repoPath string) {
		if err := pane.EnterGitNavigator(repoPath, ""); err != nil {
			w.showSlashError(fmt.Errorf("open git navigator: %w", err))
			return
		}
		if w.panels.ActivePaneIndex() == side && pane.SnapshotRepoRoot() != "" {
			_ = w.sh.SetDir(pane.SnapshotRepoRoot())
		}
		w.invalidate()
	}
	pane.OnOpenCommit = func(repoRoot, commitHash string, branches []string) {
		nav := pane.Navigator()
		var repo *gitcore.Repository
		if nav != nil {
			repo = nav.Repository()
		}
		if repo == nil {
			var err error
			repo, err = gitcore.Open(repoRoot)
			if err != nil {
				w.showSlashError(fmt.Errorf("open repository: %w", err))
				return
			}
		}
		tfs, mountPath, err := w.snapshotMounts.Acquire(repo, commitHash)
		if err != nil {
			w.showSlashError(fmt.Errorf("open commit snapshot: %w", err))
			return
		}
		if err := pane.EnterGitSnapshot(repoRoot, commitHash, branches, tfs, mountPath); err != nil {
			_ = w.snapshotMounts.Release(repoRoot, commitHash)
			w.showSlashError(fmt.Errorf("enter commit snapshot: %w", err))
			return
		}
		if mountPath != "" && w.panels.ActivePaneIndex() == side {
			_ = w.sh.SetDir(mountPath)
		}
		w.invalidate()
	}
	pane.OnExitSnapshot = func(repoRoot, commitHash string) {
		hadMount := pane.SnapshotMountPath() != ""
		if hadMount && w.panels.ActivePaneIndex() == side && repoRoot != "" {
			_ = w.sh.SetDir(repoRoot)
		}
		pane.ExitGitSnapshot()
		_ = w.snapshotMounts.Release(repoRoot, commitHash)
		w.invalidate()
	}
	pane.OnExitGit = func(repoRoot string) {
		pane.ExitGitNavigator()
		if w.panels.ActivePaneIndex() == side && repoRoot != "" {
			_ = w.sh.SetDir(repoRoot)
		}
		w.invalidate()
	}
	pane.OnSnapshotOpenFile = func(tfs *gitcore.TreeFS, relPath, displayPath string) {
		w.openSnapshotEditor(pane, tfs, relPath, displayPath)
	}
	pane.OnEditCommit = func(repoRoot, commitHash string) {
		w.openCommitMetadataEditor(pane, repoRoot, commitHash)
	}
	pane.OnOpenCommitFile = func(repoRoot, commitHash, relPath string, status byte) {
		w.openCommitFileDiff(repoRoot, commitHash, relPath, status)
	}
}

func (w *AppWidget) openCommitMetadataEditor(pane *filemanager.FilePaneWidget, repoRoot, commitHash string) {
	var repo *gitcore.Repository
	if pane != nil && pane.Navigator() != nil {
		repo = pane.Navigator().Repository()
	}
	ced, err := filemanager.NewGitCommitEditor(repo, repoRoot, commitHash)
	if err != nil {
		w.showSlashError(fmt.Errorf("open commit metadata editor: %w", err))
		return
	}
	ced.OnOpenFile = func(root, hash, relPath string, status byte) {
		w.openCommitFileDiff(root, hash, relPath, status)
	}
	ced.OnSaved = func(newHash string) {
		if pane == nil {
			return
		}
		switch pane.Mode() {
		case filemanager.GitNavMode:
			_ = pane.EnterGitNavigator(repoRoot, newHash)
		case filemanager.GitSnapshotMode:
			if r, err := gitcore.Open(repoRoot); err == nil {
				if tfs, mp, err := w.snapshotMounts.Acquire(r, newHash); err == nil {
					_ = pane.EnterGitSnapshot(repoRoot, newHash, nil, tfs, mp)
				}
			}
		}
		w.invalidate()
	}
	ced.OnClose = func() {
		w.mu.Lock()
		w.commitEditor = nil
		w.mu.Unlock()
		w.invalidate()
	}
	w.mu.Lock()
	w.commitEditor = ced
	w.mu.Unlock()
	w.invalidate()
}

func (w *AppWidget) openCommitFileDiff(repoRoot, commitHash, relPath string, status byte) {
	repo, err := gitcore.Open(repoRoot)
	if err != nil {
		w.showSlashError(fmt.Errorf("open repository: %w", err))
		return
	}
	tfs, err := gitcore.OpenTreeFS(repo, commitHash)
	if err != nil {
		w.showSlashError(fmt.Errorf("open commit tree: %w", err))
		return
	}
	var data []byte
	if status != 'D' {
		data, err = tfs.ReadFile(relPath)
		if err != nil {
			w.showSlashError(fmt.Errorf("read %q: %w", relPath, err))
			return
		}
	}
	shortHash := tfs.ShortHash()
	ed := editor.NewReadOnlyContentEditor(shortHash+":"+relPath, data)
	if parentBlob, leftLabel, rightLabel, changed := tfs.DiffBase(relPath); changed {
		ed.SetDiffSides(parentBlob, leftLabel, rightLabel)
		if status == 'M' || status == 'D' {
			ed.EnterDiffMode()
		}
	}
	ed.OnCloseFunc = func() {
		w.mu.Lock()
		w.editor = nil
		w.mu.Unlock()
		w.invalidate()
	}
	w.mu.Lock()
	w.editor = ed
	w.mu.Unlock()
	w.invalidate()
}

func (w *AppWidget) openSnapshotEditor(pane *filemanager.FilePaneWidget, tfs *gitcore.TreeFS, relPath, displayPath string) {
	if pane == nil || tfs == nil {
		return
	}
	var ed *editor.EditorWidget
	if mp := pane.SnapshotMountPath(); mp != "" {
		mountedFile := strings.TrimSuffix(mp, "/") + "/" + strings.TrimPrefix(relPath, "/")
		var err error
		ed, err = editor.NewReadOnlyEditor(mountedFile)
		if err != nil {
			w.showSlashError(fmt.Errorf("open %q: %w", displayPath, err))
			return
		}
	} else {
		data, err := tfs.ReadFile(relPath)
		if err != nil {
			w.showSlashError(fmt.Errorf("read %q: %w", displayPath, err))
			return
		}
		ed = editor.NewReadOnlyContentEditor(displayPath, data)
	}
	if parentBlob, leftLabel, rightLabel, changed := tfs.DiffBase(relPath); changed {
		ed.SetDiffSides(parentBlob, leftLabel, rightLabel)
		if tfs.ChangeStatus(relPath) == 'M' {
			ed.EnterDiffMode()
		}
	}
	ed.OnCloseFunc = func() {
		w.mu.Lock()
		w.editor = nil
		w.mu.Unlock()
		w.invalidate()
	}
	w.mu.Lock()
	w.editor = ed
	w.mu.Unlock()
	w.invalidate()
}

func (w *AppWidget) syncPaneToShellDir(pane *filemanager.FilePaneWidget, cwd string) {
	if pane == nil || cwd == "" {
		return
	}
	switch pane.Mode() {
	case filemanager.GitNavMode:
		// If the user ran `cd <path>` (including `cd .git`), leave the Git Navigator.
		if filepath.Clean(cwd) != filepath.Clean(pane.SnapshotRepoRoot()) {
			pane.ResetToDirMode()
			_ = pane.LoadDir(cwd)
		}
		return
	case filemanager.GitSnapshotMode:
		mp := pane.SnapshotMountPath()
		if mp != "" {
			cleanCWD := strings.TrimRight(strings.ReplaceAll(cwd, `\`, "/"), "/")
			cleanMP := strings.TrimRight(strings.ReplaceAll(mp, `\`, "/"), "/")
			if cleanCWD == cleanMP || strings.HasPrefix(cleanCWD, cleanMP+"/") {
				if cleanCWD != strings.TrimRight(strings.ReplaceAll(pane.Dir(), `\`, "/"), "/") {
					_ = pane.LoadDir(cwd)
				}
				return
			}
		} else if filepath.Clean(cwd) == filepath.Clean(pane.SnapshotRepoRoot()) {
			return
		}
		repoRoot := pane.SnapshotRepoRoot()
		commitHash := pane.SnapshotCommitHash()
		pane.ResetToDirMode()
		_ = w.snapshotMounts.Release(repoRoot, commitHash)
		_ = pane.LoadDir(cwd)
		return
	default:
		if filepath.Clean(cwd) != filepath.Clean(pane.Dir()) {
			_ = pane.LoadDir(cwd)
		} else {
			_ = pane.Refresh()
		}
	}
}

func (w *AppWidget) guardSnapshotReadOnly(active *filemanager.FilePaneWidget) bool {
	if active == nil || active.Mode() != filemanager.GitSnapshotMode {
		return false
	}
	w.showSlashError(fmt.Errorf("read-only git snapshot"))
	return true
}

func (w *AppWidget) openSnapshotEditorOnSelected(active *filemanager.FilePaneWidget) {
	if active == nil || active.Mode() != filemanager.GitSnapshotMode {
		return
	}
	item, ok := active.SelectedItem()
	if !ok || item.IsDir() || item.Name() == ".." {
		return
	}
	rel := active.SnapshotRelPath(item.Name())
	shortHash := active.SnapshotCommitHash()
	if len(shortHash) > 7 {
		shortHash = shortHash[:7]
	}
	w.openSnapshotEditor(active, active.SnapshotTreeFS(), rel, shortHash+":"+rel)
}

func (w *AppWidget) openSnapshotCopyOutDialog(active *filemanager.FilePaneWidget) {
	if active == nil || active.Mode() != filemanager.GitSnapshotMode {
		return
	}
	tfs := active.SnapshotTreeFS()
	if tfs == nil {
		return
	}
	var names []string
	if marked := active.MarkedNames(); len(marked) > 0 {
		names = marked
	} else if item, ok := active.SelectedItem(); ok && item.Name() != ".." {
		names = []string{item.Name()}
	}
	if len(names) == 0 {
		return
	}
	dest := w.panels.OtherDir()
	if dest == "" {
		dest = active.SnapshotRepoRoot()
	}
	summary := dialog.SummarizeSources(names)
	w.setDialog(dialog.NewCopySelectedDialog(
		summary,
		w.newPathInput(dest),
		func(dstRaw string) {
			w.rememberPaths(dstRaw)
			w.closeDialog()
			dstDir := w.resolveShellPath(dstRaw)
			if err := os.MkdirAll(dstDir, 0o755); err != nil {
				w.showSlashError(fmt.Errorf("copy snapshot to %q: %w", dstDir, err))
				return
			}
			for _, name := range names {
				rel := active.SnapshotRelPath(name)
				if err := copyTreePath(tfs, rel, filepath.Join(dstDir, name)); err != nil {
					w.showSlashError(fmt.Errorf("copy %q: %w", rel, err))
					return
				}
			}
			w.refreshPanels()
			w.invalidate()
		},
		w.closeDialog,
	))
}

func copyTreePath(tfs *gitcore.TreeFS, rel, dst string) error {
	info, err := tfs.StatInfo(rel)
	if err != nil {
		return err
	}
	if info.IsDir {
		if err := os.MkdirAll(dst, 0o755); err != nil {
			return err
		}
		entries, err := tfs.ListDir(rel)
		if err != nil {
			return err
		}
		for _, e := range entries {
			childRel := e.Name
			if rel != "" {
				childRel = rel + "/" + e.Name
			}
			if err := copyTreePath(tfs, childRel, filepath.Join(dst, e.Name)); err != nil {
				return err
			}
		}
		return nil
	}
	data, err := tfs.ReadFile(rel)
	if err != nil {
		return err
	}
	mode := os.FileMode(0o644)
	if info.IsExec {
		mode = 0o755
	}
	return os.WriteFile(dst, data, mode)
}
