package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	copyMarker      = ".opsmaru-populated"
	copyStagePrefix = ".opsmaru-copy-"
	copyLockTimeout = 30 * time.Second
	copyStateLimit  = 1024
)

type copyState struct {
	Phase string `json:"phase"`
	Owner string `json:"owner"`
	Stage string `json:"stage"`
}

func populateVolume(volume, source string, spec mountSpec) error {
	marker, err := lockVolume(volume)
	if err != nil {
		return err
	}
	defer marker.Close()

	state, err := readCopyState(marker)
	if err != nil {
		return fmt.Errorf("read copy-up marker: %w", err)
	}
	if state.Phase == "done" {
		return nil
	}
	if state.Phase == "publishing" {
		return errors.New("copy-up marker records interrupted publication; inspect the volume before starting it")
	}
	if state.Phase == "staging" && (spec.noCopy || state.Owner != spec.owner) {
		return errors.New("copy-up marker is owned by a different population; recover with the original image and target")
	}
	if spec.noCopy {
		return nil
	}

	empty, err := volumeContainsOnly(volume, copyMarker, state.Stage)
	if err != nil {
		return err
	}
	if !empty {
		if state.Phase == "staging" {
			return errors.New("copy-up marker records staging but the volume now contains other files")
		}
		return writeCopyState(volume, marker, copyState{Phase: "done"})
	}
	if state.Phase == "staging" {
		if err := removeInterruptedStage(volume, state.Stage); err != nil {
			return err
		}
	} else {
		var id [16]byte
		rand.Read(id[:])
		state = copyState{Phase: "staging", Owner: spec.owner, Stage: copyStagePrefix + hex.EncodeToString(id[:])}
		if err := writeCopyState(volume, marker, state); err != nil {
			return err
		}
	}

	stage := filepath.Join(volume, state.Stage)
	if err := os.Mkdir(stage, 0o700); err != nil {
		return err
	}
	info, err := stageImageContents(source, stage)
	if err != nil {
		return err
	}
	if _, err := os.Lstat(filepath.Join(stage, copyMarker)); err == nil {
		return errors.New("image volume contains the reserved copy-up marker name")
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	empty, err = volumeContainsOnly(volume, copyMarker, state.Stage)
	if err != nil {
		return err
	}
	if !empty {
		return errors.New("volume contents changed during copy-up staging")
	}

	// After the durable publishing transition no retry may copy over any
	// subset that reached the volume root, even if the requesting owner agrees.
	state.Phase = "publishing"
	if err := writeCopyState(volume, marker, state); err != nil {
		return err
	}
	if err := publishImageContents(volume, source, stage, info); err != nil {
		return fmt.Errorf("publish volume contents: %w", err)
	}
	return writeCopyState(volume, marker, copyState{Phase: "done"})
}

func lockVolume(volume string) (*os.File, error) {
	name := filepath.Join(volume, copyMarker)
	marker, err := os.OpenFile(name, os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open copy-up marker: %w", err)
	}
	info, err := marker.Stat()
	if err == nil && (!info.Mode().IsRegular() || info.Sys().(*syscall.Stat_t).Nlink != 1) {
		err = errors.New("copy-up marker must be a regular file with one link")
	}
	if err == nil {
		err = takeCopyLock(marker)
	}
	if err == nil {
		err = checkCopyMarker(volume, marker)
	}
	if err != nil {
		marker.Close()
		return nil, err
	}
	return marker, nil
}

func takeCopyLock(marker *os.File) error {
	deadline := time.Now().Add(copyLockTimeout)
	for {
		err := syscall.Flock(int(marker.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EINTR) {
			return fmt.Errorf("lock copy-up marker: %w", err)
		}
		if time.Now().After(deadline) {
			return errors.New("timed out waiting for the volume copy-up lock")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func checkCopyMarker(volume string, marker *os.File) error {
	pathInfo, err := os.Lstat(filepath.Join(volume, copyMarker))
	if err != nil {
		return err
	}
	opened, err := marker.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(pathInfo, opened) || opened.Sys().(*syscall.Stat_t).Nlink != 1 {
		return errors.New("copy-up marker changed while locked")
	}
	return nil
}

func readCopyState(marker *os.File) (copyState, error) {
	var state copyState
	data, err := io.ReadAll(io.LimitReader(marker, copyStateLimit+1))
	if err != nil {
		return state, err
	}
	switch string(data) {
	case "":
		return state, nil
	case "done", "done\n":
		return copyState{Phase: "done"}, nil
	}
	if len(data) > copyStateLimit || decodeStrict(data, &state) != nil ||
		(state.Phase != "staging" && state.Phase != "publishing") ||
		!validCopyOwner(state.Owner) || !validCopyStage(state.Stage) {
		return copyState{}, errors.New("invalid or interrupted copy-up marker")
	}
	return state, nil
}

func validCopyStage(name string) bool {
	id, ok := strings.CutPrefix(name, copyStagePrefix)
	if !ok || len(id) != 32 || id != strings.ToLower(id) {
		return false
	}
	_, err := hex.DecodeString(id)
	return err == nil
}

func writeCopyState(volume string, marker *os.File, state copyState) error {
	if err := checkCopyMarker(volume, marker); err != nil {
		return err
	}
	data := []byte("done\n")
	if state.Phase != "done" {
		encoded, err := json.Marshal(state)
		if err != nil {
			return err
		}
		data = append(encoded, '\n')
	}
	// Write the new state before shortening the file. A short write or torn
	// transition leaves an invalid marker that future starts refuse.
	if _, err := marker.WriteAt(data, 0); err != nil {
		return fmt.Errorf("write copy-up marker: %w", err)
	}
	if err := marker.Truncate(int64(len(data))); err != nil {
		return err
	}
	if err := marker.Sync(); err != nil {
		return err
	}
	return syncDir(volume)
}

func volumeContainsOnly(volume, marker, stage string) (bool, error) {
	dir, err := os.Open(volume)
	if err != nil {
		return false, err
	}
	defer dir.Close()
	names, err := dir.Readdirnames(3)
	if err != nil && !errors.Is(err, io.EOF) {
		return false, err
	}
	for _, name := range names {
		if name != marker && name != stage {
			return false, nil
		}
	}
	return true, nil
}

func removeInterruptedStage(volume, stage string) error {
	name := filepath.Join(volume, stage)
	info, err := os.Lstat(name)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return errors.New("copy-up staging path is not a directory")
	}
	return os.RemoveAll(name)
}

func stageImageContents(source, stage string) (os.FileInfo, error) {
	info, err := os.Lstat(source)
	if errors.Is(err, os.ErrNotExist) {
		return nil, syncDir(stage)
	}
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, errors.New("image volume target is not a directory")
	}
	if err := copyImageChildren(source, stage, make(map[fileIdentity]string)); err != nil {
		return nil, err
	}
	return info, syncDir(stage)
}

func publishImageContents(volume, source, stage string, info os.FileInfo) error {
	children, err := os.ReadDir(stage)
	if err != nil {
		return err
	}
	for _, child := range children {
		if err := renameIntoVolume(filepath.Join(stage, child.Name()), filepath.Join(volume, child.Name())); err != nil {
			return err
		}
	}
	if err := os.Remove(stage); err != nil {
		return err
	}
	if info != nil {
		if err := copyImageMetadata(source, volume, info); err != nil {
			return err
		}
	}
	return syncDir(volume)
}

type fileIdentity struct{ device, inode uint64 }

func copyImageChildren(source, dest string, links map[fileIdentity]string) error {
	children, err := os.ReadDir(source)
	if err != nil {
		return err
	}
	for _, child := range children {
		if err := copyImageEntry(filepath.Join(source, child.Name()), filepath.Join(dest, child.Name()), links); err != nil {
			return fmt.Errorf("copy image entry %q: %w", child.Name(), err)
		}
	}
	return nil
}

func copyImageEntry(source, dest string, links map[fileIdentity]string) error {
	info, err := os.Lstat(source)
	if err != nil {
		return err
	}
	switch {
	case info.IsDir():
		if err := os.Mkdir(dest, 0o700); err != nil {
			return err
		}
		if err := copyImageChildren(source, dest, links); err != nil {
			return err
		}
	case info.Mode()&os.ModeSymlink != 0:
		link, err := os.Readlink(source)
		if err != nil {
			return err
		}
		if err := os.Symlink(link, dest); err != nil {
			return err
		}
	case info.Mode().IsRegular():
		ids := info.Sys().(*syscall.Stat_t)
		identity := fileIdentity{uint64(ids.Dev), ids.Ino}
		if earlier, linked := links[identity]; linked {
			return os.Link(earlier, dest)
		}
		if err := copyImageFile(source, dest, info); err != nil {
			return err
		}
		if ids.Nlink > 1 {
			links[identity] = dest
		}
		return nil
	default:
		return fmt.Errorf("unsupported image volume entry type %s", info.Mode().Type())
	}
	if err := copyImageMetadata(source, dest, info); err != nil {
		return err
	}
	if info.IsDir() {
		return syncDir(dest)
	}
	return nil
}

func copyImageFile(source, dest string, info os.FileInfo) error {
	input, err := os.OpenFile(source, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer input.Close()
	observation, err := input.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(info, observation) || !observation.Mode().IsRegular() {
		return errors.New("image volume file changed before copy")
	}
	output, err := os.OpenFile(dest, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	defer output.Close()
	if _, err := io.Copy(output, input); err != nil {
		return err
	}
	if err := copyImageMetadata(source, dest, info); err != nil {
		return err
	}
	return output.Sync()
}

func copyImageMetadata(source, dest string, info os.FileInfo) error {
	stat := info.Sys().(*syscall.Stat_t)
	target, err := os.Lstat(dest)
	if err != nil {
		return err
	}
	ids := target.Sys().(*syscall.Stat_t)
	if stat.Uid != ids.Uid || stat.Gid != ids.Gid {
		if err := os.Lchown(dest, int(stat.Uid), int(stat.Gid)); err != nil {
			return err
		}
	}
	if mode := info.Mode(); mode&os.ModeSymlink == 0 {
		permissions := mode.Perm() | mode&(os.ModeSticky|os.ModeSetuid|os.ModeSetgid)
		if err := os.Chmod(dest, permissions); err != nil {
			return err
		}
	}
	if err := copyImageXattrs(source, dest); err != nil {
		return err
	}
	return restoreImageTimes(dest, stat, info)
}
