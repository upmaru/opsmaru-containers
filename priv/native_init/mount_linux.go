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
	atFollow           = 0x400
	renameNoReplace    = 1
	maxXattrSize       = 64 << 10
	// O_PATH works for metadata-only access even when the copied mode is 0000.
	readCopyLink = 0x200000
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

func (m hostMounts) bindDirectory(source *os.File, target string, readOnly bool) error {
	err := m.bind(fmt.Sprintf("/proc/self/fd/%d", source.Fd()), target, readOnly)
	runtime.KeepAlive(source)
	return err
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

func openCopyLeaf(parent *copyDirectory, name string, flags int, mode uint32) (*os.File, error) {
	// The parent is already held, and the single final component must never
	// be resolved by os.Root's in-root symlink traversal.
	for {
		fd, err := syscall.Openat(int(parent.file.Fd()), name, flags|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, mode)
		runtime.KeepAlive(parent)
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		if err != nil {
			return nil, &os.PathError{Op: "open copy-up entry", Path: name, Err: err}
		}
		return os.NewFile(uintptr(fd), name), nil
	}
}

func renameIntoVolume(source, dest *copyDirectory, name string) error {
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
	path, err := syscall.BytePtrFromString(name)
	if err != nil {
		return err
	}
	_, _, errno := syscall.Syscall6(number, source.file.Fd(), uintptr(unsafe.Pointer(path)),
		dest.file.Fd(), uintptr(unsafe.Pointer(path)), renameNoReplace, 0)
	runtime.KeepAlive(source)
	runtime.KeepAlive(dest)
	if errno != 0 {
		return &os.PathError{Op: "publish without replacement", Path: name, Err: errno}
	}
	return nil
}

func linkImageFile(source *os.File, dest *copyDirectory, name string) error {
	oldPath, err := syscall.BytePtrFromString(fmt.Sprintf("/proc/self/fd/%d", source.Fd()))
	if err != nil {
		return err
	}
	newPath, err := syscall.BytePtrFromString(name)
	if err != nil {
		return err
	}
	dir := atCurrentDirectory
	// Follow the kernel descriptor link, not an entry in the shared stage.
	_, _, errno := syscall.Syscall6(syscall.SYS_LINKAT, uintptr(dir), uintptr(unsafe.Pointer(oldPath)),
		dest.file.Fd(), uintptr(unsafe.Pointer(newPath)), atFollow, 0)
	runtime.KeepAlive(source)
	runtime.KeepAlive(dest)
	if errno != 0 {
		return &os.PathError{Op: "copy hard link", Path: name, Err: errno}
	}
	return nil
}

func restoreImageTimes(file *os.File, name string, stat *syscall.Stat_t, _ os.FileInfo) error {
	var relative *byte
	var flags uintptr
	if name != "" {
		var err error
		relative, err = syscall.BytePtrFromString(name)
		if err != nil {
			return err
		}
		flags = atNoFollow
	}
	times := [2]syscall.Timespec{stat.Atim, stat.Mtim}
	// A null pathname makes the kernel operate on the held file descriptor.
	_, _, errno := syscall.Syscall6(syscall.SYS_UTIMENSAT, file.Fd(), uintptr(unsafe.Pointer(relative)),
		uintptr(unsafe.Pointer(&times[0])), flags, 0, 0)
	runtime.KeepAlive(file)
	if errno != 0 {
		return &os.PathError{Op: "restore timestamps", Path: name, Err: errno}
	}
	return nil
}

func copyImageSymlinkMetadata(source string, parent *copyDirectory, name string, sourceInfo os.FileInfo) error {
	before, err := parent.root.Lstat(name)
	if err != nil {
		return err
	}
	if before.Mode()&os.ModeSymlink == 0 {
		return errors.New("copy-up symlink changed type")
	}
	owner, dest := sourceInfo.Sys().(*syscall.Stat_t), before.Sys().(*syscall.Stat_t)
	if owner.Uid != dest.Uid || owner.Gid != dest.Gid {
		relative, err := syscall.BytePtrFromString(name)
		if err != nil {
			return err
		}
		_, _, errno := syscall.Syscall6(syscall.SYS_FCHOWNAT, parent.file.Fd(), uintptr(unsafe.Pointer(relative)),
			uintptr(owner.Uid), uintptr(owner.Gid), atNoFollow, 0)
		runtime.KeepAlive(parent)
		if errno != 0 {
			return errno
		}
	}
	if err := copyImageXattrs(source, parent.file, name); err != nil {
		return err
	}
	if err := restoreImageTimes(parent.file, name, owner, sourceInfo); err != nil {
		return err
	}
	after, err := parent.root.Lstat(name)
	if err != nil {
		return err
	}
	if !os.SameFile(before, after) {
		return errors.New("copy-up symlink changed identity")
	}
	return nil
}

func copyImageXattrs(source string, dest *os.File, link string) error {
	src, err := syscall.BytePtrFromString(source)
	if err != nil {
		return err
	}
	var dst *byte
	if link != "" {
		// LSETXATTR does not follow the leaf. The prefix refers to the open
		// parent, so renaming the stage cannot redirect these attributes.
		dst, err = syscall.BytePtrFromString(fmt.Sprintf("/proc/self/fd/%d/%s", dest.Fd(), link))
		if err != nil {
			return err
		}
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
		if err := copyOneXattr(src, dest, dst, key); err != nil {
			return fmt.Errorf("copy xattr %q: %w", name, err)
		}
	}
	return nil
}

func copyOneXattr(src *byte, dest *os.File, link, name *byte) error {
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
	if link != nil {
		_, _, errno = syscall.Syscall6(syscall.SYS_LSETXATTR, uintptr(unsafe.Pointer(link)),
			uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&value[0])), n, 0, 0)
	} else {
		_, _, errno = syscall.Syscall6(syscall.SYS_FSETXATTR, dest.Fd(),
			uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&value[0])), n, 0, 0)
	}
	runtime.KeepAlive(dest)
	if errno != 0 {
		return errno
	}
	return nil
}
