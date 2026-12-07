//go:build !linux

package main

import (
	"errors"
	"os"
	"syscall"
)

type hostMounts struct{}

var errMountPlatform = errors.New("native mounts require Linux")

func (hostMounts) staged(string) error               { return errMountPlatform }
func (hostMounts) bind(string, string, bool) error   { return errMountPlatform }
func (hostMounts) tmpfs(string, int64, uint32) error { return errMountPlatform }
func (hostMounts) unmount(string) error              { return errMountPlatform }

// Non-Linux builds are used only by local fixtures. Linux publication uses
// the kernel's atomic no-replace rename for concurrent writers.
func renameIntoVolume(source, dest string) error {
	if _, err := os.Lstat(dest); err == nil {
		return os.ErrExist
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return os.Rename(source, dest)
}

func restoreImageTimes(path string, _ *syscall.Stat_t, info os.FileInfo) error {
	if info.Mode()&os.ModeSymlink != 0 {
		return nil
	}
	return os.Chtimes(path, info.ModTime(), info.ModTime())
}

func copyImageXattrs(string, string) error { return nil }
