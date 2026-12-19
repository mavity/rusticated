//go:build !windows

package filemanager

import (
	"os"
	"time"
)

func latestFileTime(info os.FileInfo) time.Time {
	if info == nil {
		return time.Time{}
	}
	return info.ModTime()
}
