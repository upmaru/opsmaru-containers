//go:build linux

package main

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"os"
	"runtime"
	"strings"
	"syscall"
	"unsafe"
)

const (
	atCurrentDirectory = -100
	atNoFollow         = 0x100
	renameNoReplace    = 1
	maxXattrSize       = 64 << 10
)

type hostMounts struct{}

func (hostMounts) staged(source string) error {
	file, err := os.Open("/proc/self/mountinfo")
	if err != nil {
		return err
	}
	defer file.Close()
	lines := bufio.NewScanner(file)
	lines.Buffer(make([]byte, 4096), 1<<20)
	for lines.Scan() {
		fields := strings.Fields(lines.Text())
		if len(fields) > 4 && fields[4] == source {
			return nil
		}
	}
	if err := lines.Err(); err != nil {
		return err
	}
	return fmt.Errorf("volume stage %s is not mounted", source)
}

func (m hostMounts) bind(source, target string, readOnly bool) error {
	if err := syscall.Mount(source, target, "", syscall.MS_BIND, ""); err != nil {
		return err
	}
	if !readOnly {
		return nil
	}
	if err := remountReadOnly(target); err != nil {
		_ = m.unmount(target)
		return err
	}
	return nil
}

func remountReadOnly(target string) error {
	var stat syscall.Statfs_t
	if err := syscall.Statfs(target, &stat); err != nil {
		return err
	}
	// Bind remount replaces inode-facing mount flags. Retain restrictions the
	// source already had, including flags locked by an outer user namespace.
	inherited := uintptr(stat.Flags) & (syscall.MS_NOSUID | syscall.MS_NODEV | syscall.MS_NOEXEC |
		syscall.MS_NOATIME | syscall.MS_NODIRATIME)
	const statRelatime = 0x1000
	if stat.Flags&statRelatime != 0 {
		inherited |= syscall.MS_RELATIME
	}
	return syscall.Mount("", target, "", syscall.MS_BIND|syscall.MS_REMOUNT|syscall.MS_RDONLY|inherited, "")
}

func (hostMounts) tmpfs(target string, size int64, mode uint32) error {
	options := fmt.Sprintf("mode=%o", mode)
	if size > 0 {
		options += fmt.Sprintf(",size=%d", size)
	}
	return syscall.Mount("tmpfs", target, "tmpfs", syscall.MS_NOSUID|syscall.MS_NODEV, options)
}

func (hostMounts) unmount(target string) error {
	return syscall.Unmount(target, syscall.MNT_DETACH)
}

func renameIntoVolume(source, dest string) error {
	// The standard syscall package does not publish SYS_RENAMEAT2 on amd64.
	var number uintptr
	switch runtime.GOARCH {
	case "amd64":
		number = 316
	case "arm64":
		number = 276
	default:
		return errors.New("volume publication supports Linux amd64 and arm64")
	}
	oldPath, err := syscall.BytePtrFromString(source)
	if err != nil {
		return err
	}
	newPath, err := syscall.BytePtrFromString(dest)
	if err != nil {
		return err
	}
	dir := atCurrentDirectory
	_, _, errno := syscall.Syscall6(number, uintptr(dir), uintptr(unsafe.Pointer(oldPath)),
		uintptr(dir), uintptr(unsafe.Pointer(newPath)), renameNoReplace, 0)
	if errno != 0 {
		return &os.LinkError{Op: "publish without replacement", Old: source, New: dest, Err: errno}
	}
	return nil
}

func restoreImageTimes(path string, stat *syscall.Stat_t, _ os.FileInfo) error {
	name, err := syscall.BytePtrFromString(path)
	if err != nil {
		return err
	}
	dir := atCurrentDirectory
	times := [2]syscall.Timespec{stat.Atim, stat.Mtim}
	_, _, errno := syscall.Syscall6(syscall.SYS_UTIMENSAT, uintptr(dir), uintptr(unsafe.Pointer(name)),
		uintptr(unsafe.Pointer(&times[0])), atNoFollow, 0, 0)
	if errno != 0 {
		return &os.PathError{Op: "restore timestamps", Path: path, Err: errno}
	}
	return nil
}

func copyImageXattrs(source, dest string) error {
	src, err := syscall.BytePtrFromString(source)
	if err != nil {
		return err
	}
	dst, err := syscall.BytePtrFromString(dest)
	if err != nil {
		return err
	}
	size, _, errno := syscall.Syscall(syscall.SYS_LLISTXATTR, uintptr(unsafe.Pointer(src)), 0, 0)
	if errno == syscall.ENOTSUP {
		return nil
	}
	if errno != 0 {
		return &os.PathError{Op: "list xattrs", Path: source, Err: errno}
	}
	if size == 0 {
		return nil
	}
	if size > maxXattrSize {
		return errors.New("image xattr names exceed the Linux limit")
	}
	names := make([]byte, size)
	n, _, errno := syscall.Syscall(syscall.SYS_LLISTXATTR,
		uintptr(unsafe.Pointer(src)), uintptr(unsafe.Pointer(&names[0])), uintptr(len(names)))
	if errno != 0 {
		return &os.PathError{Op: "read xattr names", Path: source, Err: errno}
	}
	for name := range bytes.SplitSeq(names[:n], []byte{0}) {
		if len(name) == 0 {
			continue
		}
		key, err := syscall.BytePtrFromString(string(name))
		if err != nil {
			return err
		}
		if err := copyOneXattr(src, dst, key); err != nil {
			return fmt.Errorf("copy xattr %q: %w", name, err)
		}
	}
	return nil
}

func copyOneXattr(src, dst, name *byte) error {
	size, _, errno := syscall.Syscall6(syscall.SYS_LGETXATTR, uintptr(unsafe.Pointer(src)),
		uintptr(unsafe.Pointer(name)), 0, 0, 0, 0)
	if errno != 0 {
		return errno
	}
	if size > maxXattrSize {
		return errors.New("image xattr value exceeds the Linux limit")
	}
	// A one-byte minimum buffer also handles empty values without taking an
	// address outside the slice or interpreting an empty value as removal.
	value := make([]byte, max(size, 1))
	n, _, errno := syscall.Syscall6(syscall.SYS_LGETXATTR, uintptr(unsafe.Pointer(src)),
		uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&value[0])), uintptr(len(value)), 0, 0)
	if errno != 0 {
		return errno
	}
	_, _, errno = syscall.Syscall6(syscall.SYS_LSETXATTR, uintptr(unsafe.Pointer(dst)),
		uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&value[0])), n, 0, 0)
	if errno != 0 {
		return errno
	}
	return nil
}
