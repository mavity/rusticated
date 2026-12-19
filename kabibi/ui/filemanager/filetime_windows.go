//go:build windows

package filemanager

import (
	"os"
	"syscall"
	"time"
)

func latestFileTime(info os.FileInfo) time.Time {
	if info == nil {
		return time.Time{}
	}
	latest := info.ModTime()
	if attr, ok := info.Sys().(*syscall.Win32FileAttributeData); ok && attr != nil {
		if ns := attr.CreationTime.Nanoseconds(); ns > 0 {
			created := time.Unix(0, ns)
			if created.After(latest) {
				latest = created
			}
		}
	}
	return latest
}
