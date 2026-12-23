package app

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/mavity/rusticated/kabibi/browser"
	"github.com/mavity/rusticated/kabibi/ui/shell"
	"github.com/mavity/rusticated/kabibi/update"
)

var bgUpdateCheckOnce sync.Once

func (w *AppWidget) startBackgroundUpdateCheck() {
	if browser.Available() {
		return
	}
	bgUpdateCheckOnce.Do(func() {
		go func() {
			cache := update.LoadCacheState()
			now := time.Now()
			if !cache.ShouldCheck(now) {
				return
			}
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()
			remote, err := update.CheckRemote(ctx, nil, update.DefaultURL)
			cache.LastCheckUnix = now.Unix()
			if err != nil {
				_ = update.SaveCacheState(cache)
				return
			}
			cache.LatestVersion = remote.Version
			cache.PoolSHA256 = remote.PoolSHA256
			_ = update.SaveCacheState(cache)

			localVer := shell.Version()
			if remote.Version != "" && update.CompareVersions(localVer, remote.Version) < 0 {
				msg := fmt.Sprintf("Update available: %s -> %s (run /update)\n", localVer, remote.Version)
				w.dispatch(func() {
					if w.writeScrollback != nil {
						w.writeScrollback(msg)
					}
				})
			}
		}()
	})
}

func (w *AppWidget) restoreParkedState() {
	st, ok := update.ReadReloadState()
	if !ok {
		return
	}
	for k, v := range st.Env {
		if k != "" {
			_ = os.Setenv(k, v)
		}
	}
	if st.Cwd != "" {
		_ = os.Chdir(st.Cwd)
		_ = w.sh.SetDir(st.Cwd)
	}
	if w.panels != nil {
		if st.FileManager.LeftPath != "" && w.panels.Left != nil {
			_ = w.panels.Left.LoadDir(st.FileManager.LeftPath)
		}
		if st.FileManager.RightPath != "" && w.panels.Right != nil {
			_ = w.panels.Right.LoadDir(st.FileManager.RightPath)
		}
		if st.FileManager.ActivePane == "right" && w.panels.ActivePaneIndex() != 1 {
			w.panels.ToggleActivePane()
		} else if st.FileManager.ActivePane == "left" && w.panels.ActivePaneIndex() != 0 {
			w.panels.ToggleActivePane()
		}
		w.SetPanelsVisible(st.FileManager.Visible)
	}
	if st.UpdatedFrom != "" || st.UpdatedTo != "" {
		msg := fmt.Sprintf("Updated in place: %s -> %s\n", st.UpdatedFrom, st.UpdatedTo)
		if w.writeScrollback != nil {
			w.writeScrollback(msg)
		}
	}
}

func (w *AppWidget) captureParkedState(newVer string) update.ParkedState {
	envMap := make(map[string]string)
	for _, entry := range os.Environ() {
		if k, v, ok := strings.Cut(entry, "="); ok && k != "" {
			envMap[k] = v
		}
	}
	cwd := w.sh.Dir()
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	fm := update.ParkedFileManager{
		Visible:    w.PanelsVisible(),
		ActivePane: "left",
	}
	if w.panels != nil {
		if w.panels.ActivePaneIndex() == 1 {
			fm.ActivePane = "right"
		}
		if w.panels.Left != nil {
			fm.LeftPath = w.panels.Left.Dir()
			if item, ok := w.panels.Left.SelectedItem(); ok {
				fm.LeftSelected = item.Name()
			}
		}
		if w.panels.Right != nil {
			fm.RightPath = w.panels.Right.Dir()
			if item, ok := w.panels.Right.SelectedItem(); ok {
				fm.RightSelected = item.Name()
			}
		}
	}
	return update.ParkedState{
		SchemaVersion: update.ParkedStateSchemaVersion,
		UpdatedFrom:   shell.Version(),
		UpdatedTo:     newVer,
		Cwd:           cwd,
		Env:           envMap,
		CLIFlags: update.ParkedCLIFlags{
			DisableAI: w.disableAI,
		},
		FileManager: fm,
	}
}

func (w *AppWidget) startSelfUpdate(force bool) {
	if browser.Available() {
		w.showSlashError(fmt.Errorf("refresh the browser page to load the latest Kabibi"))
		return
	}
	if w.Editor() != nil {
		w.showSlashError(fmt.Errorf("save and close the editor before running /update"))
		return
	}
	emit := func(msg string) {
		w.dispatch(func() {
			if w.writeScrollback != nil {
				w.writeScrollback(msg)
			}
		})
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()

		localVer := shell.Version()
		emit(fmt.Sprintf("Checking %s...\n", update.DefaultURL))
		remote, err := update.CheckRemote(ctx, nil, update.DefaultURL)
		if err != nil && !force {
			emit(fmt.Sprintf("Update check failed: %v\n", err))
			return
		}
		if !force && remote.Version != "" && update.CompareVersions(localVer, remote.Version) >= 0 {
			emit(fmt.Sprintf("Kabibi %s is already up to date (remote %s).\n", localVer, remote.Version))
			return
		}

		argv0 := ""
		if len(os.Args) > 0 {
			argv0 = os.Args[0]
		}
		target, err := update.ResolveTargetPath(argv0)
		if err != nil {
			emit(fmt.Sprintf("Update failed (target path): %v\n", err))
			return
		}
		dir := filepath.Dir(target)
		emit(fmt.Sprintf("Downloading %s...\n", update.DefaultURL))
		tmpPath, err := update.DownloadToTemp(ctx, nil, update.DefaultURL, dir)
		if err != nil {
			emit(fmt.Sprintf("Download failed: %v\n", err))
			return
		}
		verified, entries, err := update.VerifyVegetableFile(tmpPath, remote.PoolSHA256)
		if err != nil {
			_ = os.Remove(tmpPath)
			emit(fmt.Sprintf("Verification failed: %v\n", err))
			return
		}
		if err := update.ReplaceCurrentBinary(target, tmpPath); err != nil {
			_ = os.Remove(tmpPath)
			emit(fmt.Sprintf("Replace failed: %v\n", err))
			return
		}
		newVer := verified.Version
		if newVer == "" {
			newVer = remote.Version
		}
		if !update.CanInProcessReload() {
			emit(fmt.Sprintf("Updated Kabibi: %s -> %s (restart Kabibi to launch the new version).\n", localVer, newVer))
			return
		}

		parked := w.captureParkedState(newVer)
		stateBytes, err := update.MarshalParkedState(parked)
		if err != nil {
			emit(fmt.Sprintf("Updated on disk (%s -> %s), but state marshal failed: %v (restart Kabibi).\n", localVer, newVer, err))
			return
		}
		if err := update.TriggerInProcessReload(entries, stateBytes); err != nil {
			emit(fmt.Sprintf("Updated on disk (%s -> %s), but in-place reload failed: %v (restart Kabibi).\n", localVer, newVer, err))
			return
		}
		// Reload staged successfully; yield cleanly so the runtime unwinds to PAL.
	}()
}
