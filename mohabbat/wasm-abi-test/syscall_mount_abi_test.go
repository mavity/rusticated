//go:build wasip1

package wasmabitest

import (
	"encoding/binary"
	"errors"
	"os"
	"syscall"
	"testing"
)

func encodeMountReply(reqID uint64, errno uint32, aux uint64, payload []byte) []byte {
	out := make([]byte, syscall.MountReplyHeaderSize+len(payload))
	binary.LittleEndian.PutUint64(out[0:8], reqID)
	binary.LittleEndian.PutUint64(out[8:16], aux)
	binary.LittleEndian.PutUint32(out[16:20], errno)
	binary.LittleEndian.PutUint32(out[20:24], uint32(len(payload)))
	copy(out[syscall.MountReplyHeaderSize:], payload)
	return out
}

func encodeAbiStat(kind, mode uint32, size uint64) []byte {
	out := make([]byte, 112)
	binary.LittleEndian.PutUint32(out[0:4], kind)
	binary.LittleEndian.PutUint32(out[4:8], mode)
	binary.LittleEndian.PutUint64(out[16:24], size)
	return out
}

func TestRusticatedABIUserlandMountRoundTrip(t *testing.T) {
	const mountPath = "/mnt/abi-userland-test"
	mfd, err := syscall.MountOpen(mountPath, syscall.MountFlagReadOnly)
	if err != nil {
		t.Fatalf("MountOpen(%q): %v", mountPath, err)
	}

	// Generic read/write on mount fd must fail with EINVAL.
	var scratch [64]byte
	if _, err := syscall.Read(mfd, scratch[:]); !errors.Is(err, syscall.EINVAL) {
		t.Fatalf("Read(mount_fd) err = %v, want EINVAL", err)
	}
	if _, err := syscall.Write(mfd, scratch[:4]); !errors.Is(err, syscall.EINVAL) {
		t.Fatalf("Write(mount_fd) err = %v, want EINVAL", err)
	}

	// Read-only mount rejects mutating ops with EROFS.
	if err := os.Mkdir(mountPath+"/blocked", 0o755); !errors.Is(err, syscall.EROFS) {
		t.Fatalf("Mkdir on readonly mount err = %v, want EROFS", err)
	}

	const fileContent = "hello from userland mount"
	sawShortRead := false
	serverDone := make(chan struct{})
	go func() {
		defer close(serverDone)
		// Start with an intentionally tiny buffer to exercise EMSGSIZE preservation.
		buf := make([]byte, 16)
		for {
			n, required, err := syscall.MountRead(mfd, buf)
			if err != nil {
				if errors.Is(err, syscall.EMSGSIZE) && required > uint64(len(buf)) {
					sawShortRead = true
					buf = make([]byte, required)
					continue
				}
				return
			}
			if n < syscall.MountRequestHeaderSize {
				continue
			}
			reqID := binary.LittleEndian.Uint64(buf[0:8])
			fid := binary.LittleEndian.Uint64(buf[8:16])
			offset := binary.LittleEndian.Uint64(buf[16:24])
			maxLen := binary.LittleEndian.Uint32(buf[28:32])
			payloadLen := binary.LittleEndian.Uint32(buf[32:36])
			op := buf[36]
			payload := buf[syscall.MountRequestHeaderSize : syscall.MountRequestHeaderSize+payloadLen]

			var reply []byte
			switch op {
			case syscall.MountOpStat:
				rel := string(payload)
				switch rel {
				case "":
					reply = encodeMountReply(reqID, 0, 0, encodeAbiStat(2, 0o755, 0))
				case "hello.txt":
					reply = encodeMountReply(reqID, 0, 0, encodeAbiStat(1, 0o644, uint64(len(fileContent))))
				default:
					reply = encodeMountReply(reqID, uint32(syscall.ENOENT), 0, nil)
				}
			case syscall.MountOpOpen:
				rel := string(payload)
				var kb [4]byte
				switch rel {
				case "":
					binary.LittleEndian.PutUint32(kb[:], 2) // dir
					reply = encodeMountReply(reqID, 0, 100, kb[:])
				case "hello.txt":
					binary.LittleEndian.PutUint32(kb[:], 1) // file
					reply = encodeMountReply(reqID, 0, 101, kb[:])
				default:
					reply = encodeMountReply(reqID, uint32(syscall.ENOENT), 0, nil)
				}
			case syscall.MountOpRead:
				if fid != 101 {
					reply = encodeMountReply(reqID, uint32(syscall.EBADF), 0, nil)
					break
				}
				if offset >= uint64(len(fileContent)) {
					reply = encodeMountReply(reqID, 0, 0, nil)
					break
				}
				chunk := []byte(fileContent[offset:])
				if uint32(len(chunk)) > maxLen {
					chunk = chunk[:maxLen]
				}
				reply = encodeMountReply(reqID, 0, uint64(len(chunk)), chunk)
			case syscall.MountOpReaddir:
				if fid != 100 {
					reply = encodeMountReply(reqID, uint32(syscall.ENOTDIR), 0, nil)
					break
				}
				if offset > 0 {
					reply = encodeMountReply(reqID, 0, offset, nil)
					break
				}
				entry := append([]byte{1}, []byte("hello.txt")...)
				entry = append(entry, 0)
				reply = encodeMountReply(reqID, 0, 1, entry)
			case syscall.MountOpClose:
				continue
			default:
				reply = encodeMountReply(reqID, uint32(syscall.ENOSYS), 0, nil)
			}
			if reply != nil {
				_ = syscall.MountReply(mfd, reply)
			}
		}
	}()

	info, err := os.Stat(mountPath + "/hello.txt")
	if err != nil {
		t.Fatalf("os.Stat(hello.txt): %v", err)
	}
	if info.Size() != int64(len(fileContent)) || info.IsDir() {
		t.Fatalf("Stat(hello.txt) = (size=%d, dir=%v), want (%d, false)", info.Size(), info.IsDir(), len(fileContent))
	}
	if !sawShortRead {
		t.Fatal("expected initial tiny MountRead buffer to trigger EMSGSIZE retry")
	}

	got, err := os.ReadFile(mountPath + "/hello.txt")
	if err != nil {
		t.Fatalf("os.ReadFile(hello.txt): %v", err)
	}
	if string(got) != fileContent {
		t.Fatalf("ReadFile = %q, want %q", string(got), fileContent)
	}

	entries, err := os.ReadDir(mountPath)
	if err != nil {
		t.Fatalf("os.ReadDir(%q): %v", mountPath, err)
	}
	if len(entries) != 1 || entries[0].Name() != "hello.txt" {
		t.Fatalf("ReadDir = %v, want [hello.txt]", entries)
	}

	// Verify the userland mount is discoverable from its parent and root directories.
	if parentInfo, err := os.Stat("/mnt"); err != nil || !parentInfo.IsDir() {
		t.Fatalf("os.Stat(/mnt) = (%v, %v), want directory", parentInfo, err)
	}
	parentEntries, err := os.ReadDir("/mnt")
	if err != nil {
		t.Fatalf("os.ReadDir(/mnt): %v", err)
	}
	foundMount := false
	for _, e := range parentEntries {
		if e.Name() == "abi-userland-test" && e.IsDir() {
			foundMount = true
			break
		}
	}
	if !foundMount {
		t.Fatalf("os.ReadDir(/mnt) = %v, missing abi-userland-test", parentEntries)
	}
	rootEntries, err := os.ReadDir("/")
	if err != nil {
		t.Fatalf("os.ReadDir(/): %v", err)
	}
	foundMnt := false
	for _, e := range rootEntries {
		if e.Name() == "mnt" && e.IsDir() {
			foundMnt = true
			break
		}
	}
	if !foundMnt {
		t.Fatalf("os.ReadDir(/) = %v, missing mnt", rootEntries)
	}

	// Closing mount fd unmounts cleanly and stops the server goroutine.
	if err := syscall.Close(mfd); err != nil {
		t.Fatalf("Close(mount_fd): %v", err)
	}
	<-serverDone

	if _, err := os.Stat(mountPath + "/hello.txt"); err == nil {
		t.Fatalf("expected Stat after unmount to fail, got nil")
	}
}
