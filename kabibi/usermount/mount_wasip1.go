//go:build wasip1

package usermount

import (
	"errors"
	"syscall"
)

// Start registers fs at the normalized POSIX mountPath and starts a goroutine
// serving requests via mount_read / mount_reply until Close is called.
func Start(mountPath string, fs FS, readonly bool) (*Mount, error) {
	if fs == nil {
		return nil, errors.New("usermount: nil filesystem backend")
	}
	var flags uint32
	if readonly {
		flags |= syscall.MountFlagReadOnly
	}
	fd, err := syscall.MountOpen(mountPath, flags)
	if err != nil {
		return nil, err
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		buf := make([]byte, 16*1024)
		var replyScratch []byte
		for {
			n, required, err := syscall.MountRead(fd, buf)
			if err != nil {
				if errors.Is(err, syscall.EMSGSIZE) && required > uint64(len(buf)) {
					buf = make([]byte, required)
					continue
				}
				return
			}
			req, err := DecodeRequest(buf[:n])
			if err != nil {
				continue
			}
			reply := HandleRequestInto(fs, req, readonly, &replyScratch)
			if reply != nil {
				_ = syscall.MountReply(fd, reply)
			}
		}
	}()

	return &Mount{
		path: mountPath,
		close: func() error {
			err := syscall.Close(fd)
			<-done
			return err
		},
	}, nil
}
