//go:build windows

package main

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

const fileReadAttributes = 0x0080
const shareReadWriteDelete = 0x00000001 | 0x00000002 | 0x00000004

func isWindowsExecutableHostFile(hostPath string) bool {
	if hostPath == "" {
		return false
	}
	ext := strings.ToLower(filepath.Ext(hostPath))
	if ext == ".sh" {
		return true
	}
	if ext != "" {
		pathext := os.Getenv("PATHEXT")
		if pathext == "" {
			pathext = ".COM;.EXE;.BAT;.CMD"
		}
		for _, item := range strings.Split(pathext, ";") {
			if strings.EqualFold(strings.TrimSpace(item), ext) {
				return true
			}
		}
	}
	return false
}

func populatePlatformAbiStat(fi os.FileInfo, hostPath string, noFollow bool, stat *AbiStat) {
	data, ok := fi.Sys().(*syscall.Win32FileAttributeData)
	if !ok || data == nil {
		return
	}
	switch {
	case fi.IsDir():
		stat.Mode = 0o040000 | 0o755
	case fi.Mode()&os.ModeSymlink != 0:
		stat.Mode = 0o120000 | 0o777
	default:
		readonly := (data.FileAttributes & syscall.FILE_ATTRIBUTE_READONLY) != 0
		exec := isWindowsExecutableHostFile(hostPath)
		switch {
		case readonly && exec:
			stat.Mode = 0o100000 | 0o555
		case readonly:
			stat.Mode = 0o100000 | 0o444
		case exec:
			stat.Mode = 0o100000 | 0o755
		default:
			stat.Mode = 0o100000 | 0o644
		}
	}
	stat.AccessedNs = data.LastAccessTime.Nanoseconds()
	stat.ModifiedNs = data.LastWriteTime.Nanoseconds()
	stat.CreatedNs = data.CreationTime.Nanoseconds()
	stat.ValidMask |= statValidAtime | statValidMtime | statValidBirthtime

	if hostPath == "" {
		return
	}
	pathPtr, err := syscall.UTF16PtrFromString(hostPath)
	if err != nil {
		return
	}
	attrs := uint32(syscall.FILE_FLAG_BACKUP_SEMANTICS)
	if noFollow {
		attrs |= syscall.FILE_FLAG_OPEN_REPARSE_POINT
	}
	handle, err := syscall.CreateFile(pathPtr, fileReadAttributes, shareReadWriteDelete, nil, syscall.OPEN_EXISTING, attrs, 0)
	if err != nil {
		return
	}
	defer syscall.CloseHandle(handle)

	var info syscall.ByHandleFileInformation
	if err := syscall.GetFileInformationByHandle(handle, &info); err != nil {
		return
	}
	stat.Nlink = uint64(info.NumberOfLinks)
	stat.Inode = uint64(info.FileIndexHigh)<<32 | uint64(info.FileIndexLow)
	stat.Dev = uint64(info.VolumeSerialNumber)
	stat.ValidMask |= statValidNlink | statValidInode | statValidDev
}
