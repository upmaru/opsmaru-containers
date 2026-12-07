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
	"slices"
	"strings"
	"syscall"
	"time"
)

const (
	copyMarker      = ".opsmaru-populated"
	volumeDataName  = "data"
	copyStagePrefix = ".opsmaru-copy-"
	copyLockTimeout = 30 * time.Second
	copyStateLimit  = 1024
)

type copyState struct {
	Phase string `json:"phase"`
	Owner string `json:"owner"`
	Stage string `json:"stage"`
}

type copyVolume struct {
	directory *copyDirectory
	data      *copyDirectory
	marker    *os.File
}

func populateVolume(volume, source string, spec mountSpec) (os.FileInfo, error) {
	directory, err := openCopyDirectory(volume)
	if err != nil {
		return nil, err
	}
	defer directory.close()
	marker, err := lockVolume(directory)
	if err != nil {
		return nil, err
	}
	defer marker.Close()

	state, err := readCopyState(marker)
	if err != nil {
		return nil, fmt.Errorf("read copy-up marker: %w", err)
	}
	if state.Phase == "publishing" {
		return nil, errors.New("copy-up marker records interrupted publication; inspect the volume before starting it")
	}
	if state.Phase == "staging" && (spec.noCopy || state.Owner != spec.owner) {
		return nil, errors.New("copy-up marker is owned by a different population; recover with the original image and target")
	}

	copy := copyVolume{directory: directory, data: directory, marker: marker}
	if spec.splitData {
		copy.data, err = openVolumeData(directory, marker, state)
		if err != nil {
			return nil, err
		}
		defer copy.data.close()
	}
	if err := copy.populate(source, spec, state); err != nil {
		return nil, err
	}
	return copy.data.file.Stat()
}

func openVolumeData(directory *copyDirectory, marker *os.File, state copyState) (*copyDirectory, error) {
	if err := directory.checkEntry(copyMarker, marker, false); err != nil {
		return nil, err
	}
	if err := checkVolumeLayout(directory, state.Stage); err != nil {
		return nil, err
	}
	if state.Phase == "" {
		// Create and sync the data directory before any population state can
		// claim it. An unclaimed directory may already exist after NoCopy.
		err := directory.root.Mkdir(volumeDataName, 0o755)
		if err == nil {
			err = directory.file.Sync()
		}
		if err != nil && !errors.Is(err, os.ErrExist) {
			return nil, err
		}
	}
	return directory.open(volumeDataName)
}

func checkVolumeLayout(directory *copyDirectory, stage string) error {
	known, err := volumeContainsOnly(directory, copyMarker, stage, volumeDataName)
	if err != nil {
		return err
	}
	if !known {
		return errors.New("split volume root contains unrecognized entries; inspect the volume before starting it")
	}
	return nil
}

func (volume copyVolume) validate() error {
	if err := volume.directory.checkEntry(copyMarker, volume.marker, false); err != nil {
		return err
	}
	if volume.data == volume.directory {
		return nil
	}
	if err := volume.directory.checkEntry(volumeDataName, volume.data.file, true); err != nil {
		return err
	}
	return nil
}

func (volume copyVolume) empty(stage string) (bool, error) {
	if err := volume.validate(); err != nil {
		return false, err
	}
	if volume.data == volume.directory {
		return volumeContainsOnly(volume.data, copyMarker, stage)
	}
	if err := checkVolumeLayout(volume.directory, stage); err != nil {
		return false, err
	}
	return volumeContainsOnly(volume.data)
}

func (volume copyVolume) populate(source string, spec mountSpec, state copyState) error {
	if state.Phase == "done" || spec.noCopy {
		return volume.validate()
	}

	empty, err := volume.empty(state.Stage)
	if err != nil {
		return err
	}
	if !empty {
		if state.Phase == "staging" {
			return errors.New("copy-up marker records staging but the volume now contains other files")
		}
		return writeCopyState(volume.directory, volume.marker, copyState{Phase: "done"})
	}
	recovering := state.Phase == "staging"
	if !recovering {
		var id [16]byte
		rand.Read(id[:])
		state = copyState{Phase: "staging", Owner: spec.owner, Stage: copyStagePrefix + hex.EncodeToString(id[:])}
		if err := writeCopyState(volume.directory, volume.marker, state); err != nil {
			return err
		}
	}

	stage, err := prepareCopyStage(volume.directory, volume.marker, state.Stage, recovering)
	if err != nil {
		return err
	}
	defer stage.close()
	info, err := stageImageContents(source, stage)
	if err != nil {
		return err
	}
	if !spec.splitData {
		if _, err := stage.root.Lstat(copyMarker); err == nil {
			return errors.New("image volume contains the reserved copy-up marker name")
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	empty, err = volume.empty(state.Stage)
	if err != nil {
		return err
	}
	if !empty {
		return errors.New("volume contents changed during copy-up staging")
	}
	if err := volume.directory.checkEntry(state.Stage, stage.file, true); err != nil {
		return err
	}

	// After the durable publishing transition no retry may copy over any
	// subset that reached the data directory, even if the requesting owner agrees.
	state.Phase = "publishing"
	if err := writeCopyState(volume.directory, volume.marker, state); err != nil {
		return err
	}
	if err := volume.publish(source, state.Stage, stage, info); err != nil {
		return fmt.Errorf("publish volume contents: %w", err)
	}
	return writeCopyState(volume.directory, volume.marker, copyState{Phase: "done"})
}

func lockVolume(volume *copyDirectory) (*os.File, error) {
	marker, err := openCopyLeaf(volume, copyMarker, os.O_RDWR|os.O_CREATE|syscall.O_NONBLOCK, 0o600)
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
		err = volume.checkEntry(copyMarker, marker, false)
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

func writeCopyState(volume *copyDirectory, marker *os.File, state copyState) error {
	if err := volume.checkEntry(copyMarker, marker, false); err != nil {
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
	return volume.file.Sync()
}

func volumeContainsOnly(volume *copyDirectory, allowed ...string) (bool, error) {
	dir, err := volume.root.Open(".")
	if err != nil {
		return false, err
	}
	defer dir.Close()
	names, err := dir.Readdirnames(len(allowed) + 1)
	if err != nil && !errors.Is(err, io.EOF) {
		return false, err
	}
	for _, name := range names {
		if !slices.Contains(allowed, name) {
			return false, nil
		}
	}
	return true, nil
}

func prepareCopyStage(volume *copyDirectory, marker *os.File, name string, recovering bool) (*copyDirectory, error) {
	if err := volume.checkEntry(copyMarker, marker, false); err != nil {
		return nil, err
	}
	err := volume.root.Mkdir(name, 0o700)
	if err != nil && !(recovering && errors.Is(err, os.ErrExist)) {
		return nil, err
	}
	stage, err := volume.open(name)
	if err != nil {
		return nil, err
	}
	validate := func() error {
		if err := volume.checkEntry(copyMarker, marker, false); err != nil {
			return err
		}
		return volume.checkEntry(name, stage.file, true)
	}
	if err := prepareStageEntries(stage, recovering, validate); err != nil {
		stage.close()
		return nil, err
	}
	return stage, nil
}

func prepareStageEntries(stage *copyDirectory, recovering bool, validate func() error) error {
	info, err := stage.file.Stat()
	if err != nil {
		return err
	}
	if info.Mode().Perm() != 0o700 || int(info.Sys().(*syscall.Stat_t).Uid) != os.Geteuid() {
		return errors.New("copy-up staging directory is not private to the shim")
	}
	children, err := stage.entries()
	if err != nil {
		return err
	}
	if !recovering && len(children) != 0 {
		return errors.New("new copy-up staging directory is not empty")
	}
	for _, child := range children {
		if err := validate(); err != nil {
			return err
		}
		if err := stage.root.RemoveAll(child.Name()); err != nil {
			return err
		}
	}
	return validate()
}

func stageImageContents(source string, stage *copyDirectory) (os.FileInfo, error) {
	info, err := os.Lstat(source)
	if errors.Is(err, os.ErrNotExist) {
		return nil, stage.file.Sync()
	}
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, errors.New("image volume target is not a directory")
	}
	tree := imageCopy{stage: stage, links: make(map[fileIdentity]copiedLink)}
	if err := tree.children(source, stage, "."); err != nil {
		return nil, err
	}
	return info, stage.file.Sync()
}

func (volume copyVolume) publish(source, name string, stage *copyDirectory, info os.FileInfo) error {
	children, err := stage.entries()
	if err != nil {
		return err
	}
	validate := func() error {
		if err := volume.validate(); err != nil {
			return err
		}
		return volume.directory.checkEntry(name, stage.file, true)
	}
	for _, child := range children {
		if err := validate(); err != nil {
			return err
		}
		if err := renameIntoVolume(stage, volume.data, child.Name()); err != nil {
			return err
		}
	}
	if err := stage.file.Sync(); err != nil {
		return err
	}
	if err := validate(); err != nil {
		return err
	}
	if err := volume.directory.root.Remove(name); err != nil {
		return err
	}
	if err := volume.validate(); err != nil {
		return err
	}
	if info != nil {
		if err := copyImageMetadata(source, volume.data.file, info); err != nil {
			return err
		}
	}
	return volume.data.file.Sync()
}

type fileIdentity struct{ device, inode uint64 }

func identifyFile(info os.FileInfo) fileIdentity {
	stat := info.Sys().(*syscall.Stat_t)
	return fileIdentity{device: uint64(stat.Dev), inode: stat.Ino}
}

type copiedLink struct {
	path     string
	identity fileIdentity
}

type imageCopy struct {
	stage *copyDirectory
	links map[fileIdentity]copiedLink
}

func (tree imageCopy) children(source string, dest *copyDirectory, relative string) error {
	children, err := os.ReadDir(source)
	if err != nil {
		return err
	}
	for _, child := range children {
		name := child.Name()
		if err := tree.entry(filepath.Join(source, name), dest, relative, name); err != nil {
			return fmt.Errorf("copy image entry %q: %w", name, err)
		}
	}
	return nil
}

func (tree imageCopy) entry(source string, dest *copyDirectory, relative, name string) error {
	info, err := os.Lstat(source)
	if err != nil {
		return err
	}
	switch {
	case info.IsDir():
		if err := dest.root.Mkdir(name, 0o700); err != nil {
			return err
		}
		child, err := dest.open(name)
		if err != nil {
			return err
		}
		defer child.close()
		if err := prepareStageEntries(child, false, func() error {
			return dest.checkEntry(name, child.file, true)
		}); err != nil {
			return err
		}
		if err := tree.children(source, child, filepath.Join(relative, name)); err != nil {
			return err
		}
		if err := dest.checkEntry(name, child.file, true); err != nil {
			return err
		}
		if err := copyImageMetadata(source, child.file, info); err != nil {
			return err
		}
		return child.file.Sync()
	case info.Mode()&os.ModeSymlink != 0:
		link, err := os.Readlink(source)
		if err != nil {
			return err
		}
		if err := dest.root.Symlink(link, name); err != nil {
			return err
		}
		return copyImageSymlinkMetadata(source, dest, name, info)
	case info.Mode().IsRegular():
		identity := identifyFile(info)
		if previous, linked := tree.links[identity]; linked {
			earlier, err := tree.stage.openHardLink(previous)
			if err != nil {
				return err
			}
			defer earlier.Close()
			return linkImageFile(earlier, dest, name)
		}
		output, err := copyImageFile(source, dest, name, info)
		if err != nil {
			return err
		}
		if info.Sys().(*syscall.Stat_t).Nlink == 1 {
			return output.Close()
		}
		// Save only the staged path and identity, so disjoint hard-link groups
		// never accumulate open descriptors.
		copied, statErr := output.Stat()
		if err := errors.Join(statErr, output.Close()); err != nil {
			return err
		}
		tree.links[identity] = copiedLink{path: filepath.Join(relative, name), identity: identifyFile(copied)}
		return nil
	default:
		return fmt.Errorf("unsupported image volume entry type %s", info.Mode().Type())
	}
}

func copyImageFile(source string, dest *copyDirectory, name string, info os.FileInfo) (*os.File, error) {
	input, err := os.OpenFile(source, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer input.Close()
	observation, err := input.Stat()
	if err != nil {
		return nil, err
	}
	if !os.SameFile(info, observation) || !observation.Mode().IsRegular() {
		return nil, errors.New("image volume file changed before copy")
	}
	output, err := dest.root.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, err
	}
	complete := false
	defer func() {
		if !complete {
			output.Close()
		}
	}()
	if _, err := io.Copy(output, input); err != nil {
		return nil, err
	}
	if err := dest.checkEntry(name, output, false); err != nil {
		return nil, err
	}
	if err := copyImageMetadata(source, output, info); err != nil {
		return nil, err
	}
	if err := output.Sync(); err != nil {
		return nil, err
	}
	complete = true
	return output, nil
}

func copyImageMetadata(source string, dest *os.File, info os.FileInfo) error {
	stat := info.Sys().(*syscall.Stat_t)
	target, err := dest.Stat()
	if err != nil {
		return err
	}
	ids := target.Sys().(*syscall.Stat_t)
	if stat.Uid != ids.Uid || stat.Gid != ids.Gid {
		if err := dest.Chown(int(stat.Uid), int(stat.Gid)); err != nil {
			return err
		}
	}
	mode := info.Mode()
	permissions := mode.Perm() | mode&(os.ModeSticky|os.ModeSetuid|os.ModeSetgid)
	if err := dest.Chmod(permissions); err != nil {
		return err
	}
	if err := copyImageXattrs(source, dest, ""); err != nil {
		return err
	}
	return restoreImageTimes(dest, "", stat, info)
}
