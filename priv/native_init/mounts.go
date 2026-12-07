package main

import (
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
)

type mountSystem interface {
	staged(source string) error
	bind(source, target string, readOnly bool) error
	bindDirectory(source *os.File, target string, readOnly bool) error
	tmpfs(target string, size int64, mode uint32) error
	unmount(target string) error
}

type preparedMount struct {
	spec   mountSpec
	source string
	target string
	data   os.FileInfo
}

type preparedFile struct {
	spec   generatedFile
	target string
}

func prepareMounts(paths Paths, spec Spec, system mountSystem) (func(), error) {
	mounts, files, err := planMounts(paths.Root, spec, system)
	if err != nil {
		return nil, err
	}
	// Copy all image targets before attaching any mounts. The original image
	// bytes, including those under symlinked targets, are still visible here.
	for index := range mounts {
		mount := &mounts[index]
		if mount.spec.kind == "volume" {
			data, err := populateVolume(mount.source, mount.target, mount.spec)
			if err != nil {
				return nil, fmt.Errorf("volume at %s: %w", mount.spec.target, err)
			}
			mount.data = data
		}
	}

	attached := make([]string, 0, len(mounts)+len(files))
	cleanup := func() {
		for _, target := range slices.Backward(attached) {
			if err := system.unmount(target); err != nil {
				warn("detach shim mount %s: %v", target, err)
			}
		}
	}
	for _, mount := range mounts {
		if err := attachMount(system, mount); err != nil {
			cleanup()
			return nil, fmt.Errorf("mount %s: %w", mount.spec.target, err)
		}
		attached = append(attached, mount.target)
	}
	for _, file := range files {
		if err := attachGeneratedFile(paths.State, system, file); err != nil {
			cleanup()
			return nil, fmt.Errorf("mount generated /etc/%s: %w", file.spec.basename, err)
		}
		attached = append(attached, file.target)
	}
	return cleanup, nil
}

func planMounts(root string, spec Spec, system mountSystem) ([]preparedMount, []preparedFile, error) {
	mounts := make([]preparedMount, 0, len(spec.Mounts))
	files := make([]preparedFile, 0, len(spec.Files))
	var destinations []string
	register := func(target string) error {
		for _, previous := range destinations {
			if mountsOverlap(previous, target) {
				return fmt.Errorf("mount targets resolve to overlapping paths %s and %s", previous, target)
			}
		}
		destinations = append(destinations, target)
		return nil
	}
	for _, entry := range spec.Mounts {
		resolved, err := resolveMountPath(root, entry.target)
		if err != nil {
			return nil, nil, err
		}
		if !validMountTarget(resolved, entry.kind) {
			return nil, nil, fmt.Errorf("mount target %s resolves to reserved path %s", entry.target, resolved)
		}
		if err := register(resolved); err != nil {
			return nil, nil, err
		}
		mount := preparedMount{spec: entry, target: filepath.Join(root, resolved)}
		if entry.kind == "volume" {
			mount.source, err = stageMountSource(root, entry.source, system)
			if err != nil {
				return nil, nil, err
			}
		}
		mounts = append(mounts, mount)
	}
	for _, entry := range spec.Files {
		target := "/etc/" + entry.basename
		resolved, err := resolveMountPath(root, target)
		if err != nil {
			return nil, nil, err
		}
		if resolved != target && !validMountTarget(resolved, "file") {
			return nil, nil, fmt.Errorf("generated file %s resolves to reserved path %s", target, resolved)
		}
		if err := register(resolved); err != nil {
			return nil, nil, err
		}
		files = append(files, preparedFile{spec: entry, target: filepath.Join(root, resolved)})
	}
	return mounts, files, nil
}

func stageMountSource(root, source string, system mountSystem) (string, error) {
	resolved, err := resolveMountPath(root, source)
	if err != nil {
		return "", err
	}
	if resolved != source {
		return "", fmt.Errorf("volume stage %s must not traverse symlinks", source)
	}
	name := filepath.Join(root, source)
	info, err := os.Lstat(name)
	if err != nil {
		return "", err
	}
	if !info.IsDir() {
		return "", fmt.Errorf("volume stage %s is not a directory", source)
	}
	if err := system.staged(name); err != nil {
		return "", err
	}
	return name, nil
}

// Treat absolute links as paths inside the container root, including when
// their target does not exist yet. Inspect the resolved path before mounting.
func resolveMountPath(root, name string) (string, error) {
	remaining := strings.Split(name, "/")
	var parents []string
	links := 0
	for len(remaining) > 0 {
		entry := remaining[0]
		remaining = remaining[1:]
		switch entry {
		case "", ".":
			continue
		case "..":
			if len(parents) > 0 {
				parents = parents[:len(parents)-1]
			}
			continue
		}
		candidate := filepath.Join(root, strings.Join(parents, "/"), entry)
		info, err := os.Lstat(candidate)
		if errors.Is(err, os.ErrNotExist) {
			parents = append(parents, entry)
			continue
		}
		if err != nil {
			return "", err
		}
		if info.Mode()&os.ModeSymlink == 0 {
			parents = append(parents, entry)
			continue
		}
		links++
		if links > 40 {
			return "", fmt.Errorf("mount target %s has too many symbolic links", name)
		}
		link, err := os.Readlink(candidate)
		if err != nil {
			return "", err
		}
		if path.IsAbs(link) {
			parents = parents[:0]
		}
		remaining = append(strings.Split(link, "/"), remaining...)
	}
	return "/" + strings.Join(parents, "/"), nil
}

func attachMount(system mountSystem, mount preparedMount) error {
	if err := os.MkdirAll(mount.target, 0o755); err != nil {
		return err
	}
	if mount.spec.kind == "tmpfs" {
		return system.tmpfs(mount.target, mount.spec.size, mount.spec.mode)
	}
	if !mount.spec.splitData {
		return system.bind(mount.source, mount.target, mount.spec.readOnly)
	}
	volume, err := openCopyDirectory(mount.source)
	if err != nil {
		return err
	}
	defer volume.close()
	data, err := volume.open(volumeDataName)
	if err != nil {
		return err
	}
	defer data.close()
	current, err := data.file.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(mount.data, current) {
		return errors.New("split volume data directory changed after copy-up")
	}
	return system.bindDirectory(data.file, mount.target, mount.spec.readOnly)
}

func attachGeneratedFile(state string, system mountSystem, file preparedFile) error {
	if err := os.MkdirAll(filepath.Dir(file.target), 0o755); err != nil {
		return err
	}
	target, err := os.OpenFile(file.target, os.O_RDONLY|os.O_CREATE|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0o644)
	if err != nil {
		return err
	}
	info, statErr := target.Stat()
	closeErr := target.Close()
	if err := errors.Join(statErr, closeErr); err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return errors.New("bind target must be a regular file")
	}
	source := filepath.Join(state, file.spec.basename)
	if err := writeGeneratedFile(source, file.spec.text); err != nil {
		return err
	}
	return system.bind(source, file.target, false)
}

func writeGeneratedFile(path, content string) error {
	// A later in-place rewrite must keep the inode seen through the bind mount.
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0o644)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Sys().(*syscall.Stat_t).Nlink != 1 {
		return errors.New("generated source must be a regular file with one link")
	}
	if err := file.Chmod(0o644); err != nil {
		return err
	}
	if err := file.Truncate(0); err != nil {
		return err
	}
	if _, err := file.WriteString(content); err != nil {
		return err
	}
	return file.Sync()
}
