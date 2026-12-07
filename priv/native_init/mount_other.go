//go:build !linux

package main

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
)

type hostMounts struct{}

const readCopyLink = os.O_RDONLY | syscall.O_NONBLOCK

var errMountPlatform = errors.New("native mounts require Linux")

func (hostMounts) staged(string) error                        { return errMountPlatform }
func (hostMounts) bind(string, string, bool) error            { return errMountPlatform }
func (hostMounts) bindDirectory(*os.File, string, bool) error { return errMountPlatform }
func (hostMounts) tmpfs(string, int64, uint32) error          { return errMountPlatform }
func (hostMounts) unmount(string) error                       { return errMountPlatform }

func openCopyLeaf(parent *copyDirectory, name string, flags int, mode uint32) (*os.File, error) {
	// Local fixture builds have no native guest mounts. Check the leaf
	// explicitly so these builds exercise the same refusal for symlinks.
	info, err := parent.root.Lstat(name)
	if err == nil && info.Mode()&os.ModeSymlink != 0 {
		return nil, &os.PathError{Op: "open copy-up entry", Path: name, Err: syscall.ELOOP}
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	return parent.root.OpenFile(name, flags|syscall.O_NOFOLLOW, os.FileMode(mode))
}

// Non-Linux builds are used only by local fixtures. Linux publication uses
// the kernel's atomic no-replace rename for concurrent writers.
func renameIntoVolume(source, dest *copyDirectory, name string) error {
	if _, err := dest.root.Lstat(name); err == nil {
		return os.ErrExist
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return os.Rename(filepath.Join(source.root.Name(), name), filepath.Join(dest.root.Name(), name))
}

func linkImageFile(source *os.File, dest *copyDirectory, name string) error {
	return os.Link(source.Name(), filepath.Join(dest.root.Name(), name))
}

func restoreImageTimes(file *os.File, name string, _ *syscall.Stat_t, info os.FileInfo) error {
	if name != "" {
		return nil
	}
	stamp := syscall.NsecToTimeval(info.ModTime().UnixNano())
	return syscall.Futimes(int(file.Fd()), []syscall.Timeval{stamp, stamp})
}

func copyImageSymlinkMetadata(_ string, parent *copyDirectory, name string, info os.FileInfo) error {
	target, err := parent.root.Lstat(name)
	if err != nil {
		return err
	}
	if target.Mode()&os.ModeSymlink == 0 {
		return errors.New("copy-up symlink changed type")
	}
	src, dst := info.Sys().(*syscall.Stat_t), target.Sys().(*syscall.Stat_t)
	if src.Uid == dst.Uid && src.Gid == dst.Gid {
		return nil
	}
	return parent.root.Lchown(name, int(src.Uid), int(src.Gid))
}

func copyImageXattrs(string, *os.File, string) error { return nil }
