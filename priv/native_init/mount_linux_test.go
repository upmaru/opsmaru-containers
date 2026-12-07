//go:build linux

package main

import (
	"bytes"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestLinuxVolumeCopiesXattrsAndLinkTimestamps(t *testing.T) {
	image, volume := t.TempDir(), t.TempDir()
	source := filepath.Join(image, "file")
	mustWrite(t, source, "extended attributes")
	const attribute = "user.opsmaru.fixture"
	value := []byte{0, 1, 128, 255}
	if err := syscall.Setxattr(source, attribute, value, 0); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Setxattr(source, attribute+".empty", nil, 0); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(image, "link")
	if err := os.Symlink("file", link); err != nil {
		t.Fatal(err)
	}
	stamp := syscall.NsecToTimespec(time.Unix(1_650_000_000, 123456).UnixNano())
	dir, err := openCopyDirectory(image)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.close()
	if err := restoreImageTimes(dir.file, "link", &syscall.Stat_t{Atim: stamp, Mtim: stamp}, nil); err != nil {
		t.Fatal(err)
	}
	if err := populateVolume(volume, image, mountSpec{owner: copyOwner("a")}); err != nil {
		t.Fatal(err)
	}
	var buffer [16]byte
	dest := filepath.Join(volume, "file")
	n, err := syscall.Getxattr(dest, attribute, buffer[:])
	if err != nil || !bytes.Equal(buffer[:n], value) {
		t.Fatalf("copied xattr = %v, %v", buffer, err)
	}
	if n, err := syscall.Getxattr(dest, attribute+".empty", buffer[:]); err != nil || n != 0 {
		t.Fatalf("copied empty xattr length %d, error %v", n, err)
	}
	destLink, err := os.Lstat(filepath.Join(volume, "link"))
	if err != nil {
		t.Fatal(err)
	}
	dates := destLink.Sys().(*syscall.Stat_t)
	if dates.Mtim != stamp || dates.Atim != stamp {
		t.Fatalf("symlink times not preserved: atime %v, mtime %v", dates.Atim, dates.Mtim)
	}
}
