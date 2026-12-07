package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// A copy directory pins a directory identity. Descendant operations are
// relative to the opened root, even if an entry is renamed in the volume.
type copyDirectory struct {
	root *os.Root
	file *os.File
}

func openCopyDirectory(path string) (*copyDirectory, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("copy path %s must be a directory without symlinks", path)
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, err
	}
	return holdCopyDirectory(root, info)
}

func holdCopyDirectory(root *os.Root, expected os.FileInfo) (*copyDirectory, error) {
	file, err := root.Open(".")
	if err != nil {
		root.Close()
		return nil, err
	}
	directory := &copyDirectory{root: root, file: file}
	actual, err := file.Stat()
	if err != nil {
		directory.close()
		return nil, err
	}
	if !os.SameFile(expected, actual) {
		directory.close()
		return nil, errors.New("copy directory identity changed during open")
	}
	return directory, nil
}

func (d *copyDirectory) open(name string) (*copyDirectory, error) {
	info, err := d.root.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("copy path %s must be a directory without symlinks", name)
	}
	child, err := d.root.OpenRoot(name)
	if err != nil {
		return nil, err
	}
	directory, err := holdCopyDirectory(child, info)
	if err != nil {
		return nil, err
	}
	if err := d.checkEntry(name, directory.file, true); err != nil {
		directory.close()
		return nil, err
	}
	return directory, nil
}

func (d *copyDirectory) close() {
	d.file.Close()
	d.root.Close()
}

func (d *copyDirectory) checkEntry(name string, file *os.File, directory bool) error {
	entry, err := d.root.Lstat(name)
	if err != nil {
		return err
	}
	opened, err := file.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(entry, opened) || (directory && !entry.IsDir()) ||
		(!directory && (!entry.Mode().IsRegular() || opened.Sys().(*syscall.Stat_t).Nlink != 1)) {
		return fmt.Errorf("copy-up entry %s changed identity while open", name)
	}
	return nil
}

func (d *copyDirectory) openHardLink(link copiedLink) (*os.File, error) {
	if !filepath.IsLocal(link.path) || filepath.Clean(link.path) != link.path || link.path == "." {
		return nil, errors.New("invalid relative copy-up hard link path")
	}
	parts := strings.Split(link.path, "/")
	parent := d
	defer func() {
		if parent != d {
			parent.close()
		}
	}()
	for _, component := range parts[:len(parts)-1] {
		child, err := parent.open(component)
		if err != nil {
			return nil, err
		}
		if parent != d {
			parent.close()
		}
		parent = child
	}
	file, err := openCopyLeaf(parent, parts[len(parts)-1], readCopyLink, 0)
	if err != nil {
		return nil, err
	}
	info, err := file.Stat()
	if err != nil {
		file.Close()
		return nil, err
	}
	if !info.Mode().IsRegular() || identifyFile(info) != link.identity {
		file.Close()
		return nil, fmt.Errorf("copy-up hard link source %s changed identity", link.path)
	}
	return file, nil
}

func (d *copyDirectory) entries() ([]os.DirEntry, error) {
	fd, err := d.root.Open(".")
	if err != nil {
		return nil, err
	}
	defer fd.Close()
	return fd.ReadDir(-1)
}
