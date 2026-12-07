package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func copyOwner(letter string) string {
	return "sha256:" + strings.Repeat(letter, 64)
}

func TestVolumeCopyUpPreservesContentAndMetadata(t *testing.T) {
	t.Run("legacy", func(t *testing.T) { volumeCopyUpPreservesContentAndMetadata(t, false) })
	t.Run("split", func(t *testing.T) { volumeCopyUpPreservesContentAndMetadata(t, true) })
}

func volumeCopyUpPreservesContentAndMetadata(t *testing.T, split bool) {
	t.Helper()
	image, volume := t.TempDir(), t.TempDir()
	data := volume
	if split {
		data = filepath.Join(volume, volumeDataName)
	}
	src := filepath.Join(image, "dir", "payload")
	mustWrite(t, src, "first image")
	giveRootDistinctGroup(t, image)
	sourceTime := time.Unix(1_650_000_000, 234000)
	for _, name := range []string{image, filepath.Dir(src), src} {
		if err := os.Chmod(name, 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(name, sourceTime, sourceTime); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Link(src, filepath.Join(image, "hardlink")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("dir/payload", filepath.Join(image, "symlink")); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(image, sourceTime, sourceTime); err != nil {
		t.Fatal(err)
	}

	first := mountSpec{owner: copyOwner("a"), splitData: split}
	if _, err := populateVolume(volume, image, first); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, data, "dir/payload", "first image")
	assertVolumeFile(t, volume, copyMarker, "done\n")
	for _, name := range []string{".", "dir", "dir/payload"} {
		assertCopiedMetadata(t, filepath.Join(image, name), filepath.Join(data, name))
	}
	original, err := os.Stat(filepath.Join(data, "dir/payload"))
	if err != nil {
		t.Fatal(err)
	}
	hardlink, err := os.Stat(filepath.Join(data, "hardlink"))
	if err != nil || !os.SameFile(original, hardlink) {
		t.Fatalf("hard link lost: %v", err)
	}
	if link, err := os.Readlink(filepath.Join(data, "symlink")); err != nil || link != "dir/payload" {
		t.Fatalf("symlink got %q, %v", link, err)
	}
	mustWrite(t, src, "second image")
	second := mountSpec{owner: copyOwner("b"), splitData: split}
	if _, err := populateVolume(volume, image, second); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, data, "dir/payload", "first image")
}

func giveRootDistinctGroup(t *testing.T, path string) {
	t.Helper()
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	groups, err := os.Getgroups()
	if err != nil {
		t.Fatal(err)
	}
	stat := info.Sys().(*syscall.Stat_t)
	for _, group := range groups {
		if group != int(stat.Gid) && os.Chown(path, int(stat.Uid), group) == nil {
			return
		}
	}
	t.Log("no alternative group available to the fixture user")
}

func assertCopiedMetadata(t *testing.T, source, target string) {
	t.Helper()
	want, err := os.Stat(source)
	if err != nil {
		t.Fatal(err)
	}
	got, err := os.Stat(target)
	if err != nil {
		t.Fatal(err)
	}
	if got.Mode().Perm() != want.Mode().Perm() || !got.ModTime().Equal(want.ModTime()) {
		t.Fatalf("%s mode/time = %v/%v, want %v/%v", target, got.Mode(), got.ModTime(), want.Mode(), want.ModTime())
	}
	owner, expected := got.Sys().(*syscall.Stat_t), want.Sys().(*syscall.Stat_t)
	if owner.Uid != expected.Uid || owner.Gid != expected.Gid {
		t.Fatalf("%s ownership = %d:%d, want %d:%d", target, owner.Uid, owner.Gid, expected.Uid, expected.Gid)
	}
}

func TestVolumeCopyUpPreservesExternalDataAndNoCopyDoesNotClaimVolume(t *testing.T) {
	image, external, noCopy := t.TempDir(), t.TempDir(), t.TempDir()
	mustWrite(t, filepath.Join(image, "data"), "image")
	mustWrite(t, filepath.Join(external, "data"), "external")
	if _, err := populateVolume(external, image, mountSpec{owner: copyOwner("a")}); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, external, "data", "external")
	assertVolumeFile(t, external, copyMarker, "done\n")

	if _, err := populateVolume(noCopy, image, mountSpec{noCopy: true}); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, noCopy, copyMarker, "")
	if _, err := os.Stat(filepath.Join(noCopy, "data")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("NoCopy populated the volume: %v", err)
	}
	if _, err := populateVolume(noCopy, image, mountSpec{owner: copyOwner("b")}); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, noCopy, "data", "image")
}

func TestVolumeCopyUpRecoveryKeepsOwnerAndFailsClosedAfterPublication(t *testing.T) {
	image, private, partial, malformed := t.TempDir(), t.TempDir(), t.TempDir(), t.TempDir()
	mustWrite(t, filepath.Join(image, "a"), "original image")
	state := copyState{Phase: "staging", Owner: copyOwner("a"), Stage: copyStagePrefix + strings.Repeat("1", 32)}
	writeFixtureCopyState(t, private, state)
	mustWrite(t, filepath.Join(private, state.Stage, "old"), "incomplete staging")
	if err := os.Chmod(filepath.Join(private, state.Stage), 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := populateVolume(private, image, mountSpec{owner: copyOwner("b")}); err == nil || !strings.Contains(err.Error(), "original image") {
		t.Fatalf("another image adopted staged data: %v", err)
	}
	if _, err := populateVolume(private, image, mountSpec{noCopy: true}); err == nil {
		t.Fatal("NoCopy allowed a mount with an outstanding staged copy")
	}
	assertVolumeFile(t, private, filepath.Join(state.Stage, "old"), "incomplete staging")
	if _, err := populateVolume(private, image, mountSpec{owner: state.Owner}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(private, state.Stage)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("private staging remains after recovery: %v", err)
	}
	assertVolumeFile(t, private, "a", "original image")

	state.Phase = "publishing"
	writeFixtureCopyState(t, partial, state)
	mustWrite(t, filepath.Join(partial, "a"), "already published")
	mustWrite(t, filepath.Join(partial, state.Stage, "b"), "not yet published")
	mustWrite(t, filepath.Join(malformed, copyMarker), "done\n{\"partial\":")
	mustWrite(t, filepath.Join(malformed, "a"), "previous root bytes")
	for _, candidate := range []mountSpec{{owner: state.Owner}, {owner: copyOwner("b")}, {noCopy: true}} {
		if _, err := populateVolume(partial, image, candidate); err == nil || !strings.Contains(err.Error(), "interrupted publication") {
			t.Fatalf("partly published volume was accepted: %v", err)
		}
		if _, err := populateVolume(malformed, image, candidate); err == nil || !strings.Contains(err.Error(), "invalid or interrupted") {
			t.Fatalf("malformed marker was accepted: %v", err)
		}
	}
	assertVolumeFile(t, partial, "a", "already published")
	assertVolumeFile(t, partial, filepath.Join(state.Stage, "b"), "not yet published")
	assertVolumeFile(t, malformed, "a", "previous root bytes")
}

func TestSplitVolumeNoCopyAndInterruptedCopyPreserveData(t *testing.T) {
	image, shared, partial, unrecognized := t.TempDir(), t.TempDir(), t.TempDir(), t.TempDir()
	mustWrite(t, filepath.Join(image, copyMarker), "ordinary image data")
	none := mountSpec{splitData: true, noCopy: true}
	copy := mountSpec{splitData: true, owner: copyOwner("a")}

	if _, err := populateVolume(shared, image, none); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, shared, copyMarker, "")
	data := filepath.Join(shared, volumeDataName)
	if entries, err := os.ReadDir(data); err != nil || len(entries) != 0 {
		t.Fatalf("NoCopy exposed volume metadata or image bytes: %v, %v", entries, err)
	}
	if _, err := populateVolume(shared, image, copy); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, data, copyMarker, "ordinary image data")
	assertVolumeFile(t, shared, copyMarker, "done\n")

	state := copyState{Phase: "publishing", Owner: copy.owner, Stage: copyStagePrefix + strings.Repeat("1", 32)}
	writeFixtureCopyState(t, partial, state)
	mustWrite(t, filepath.Join(partial, volumeDataName, "db"), "published data")
	mustWrite(t, filepath.Join(partial, state.Stage, "remaining"), "unpublished data")
	for _, candidate := range []mountSpec{none, copy} {
		if _, err := populateVolume(partial, image, candidate); err == nil || !strings.Contains(err.Error(), "interrupted publication") {
			t.Fatalf("mounted a partially published database: %v", err)
		}
	}
	assertVolumeFile(t, partial, filepath.Join(volumeDataName, "db"), "published data")
	assertVolumeFile(t, partial, filepath.Join(state.Stage, "remaining"), "unpublished data")

	mustWrite(t, filepath.Join(unrecognized, "existing"), "external volume data")
	if _, err := populateVolume(unrecognized, image, copy); err == nil || !strings.Contains(err.Error(), "unrecognized entries") {
		t.Fatalf("unknown existing volume layout was accepted: %v", err)
	}
	assertVolumeFile(t, unrecognized, "existing", "external volume data")
	if _, err := os.Lstat(filepath.Join(unrecognized, volumeDataName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("started a new layout beside unrelated data: %v", err)
	}
}

func TestConcurrentVolumeCopiesWaitAndKeepOneImage(t *testing.T) {
	t.Run("legacy", func(t *testing.T) { concurrentVolumeCopies(t, false) })
	t.Run("split", func(t *testing.T) { concurrentVolumeCopies(t, true) })
}

func concurrentVolumeCopies(t *testing.T, split bool) {
	volume, first, second := t.TempDir(), t.TempDir(), t.TempDir()
	mustWrite(t, filepath.Join(first, "shared"), "first")
	mustWrite(t, filepath.Join(first, "first-only"), "first")
	mustWrite(t, filepath.Join(second, "shared"), "second")
	mustWrite(t, filepath.Join(second, "second-only"), "second")
	directory, err := openCopyDirectory(volume)
	if err != nil {
		t.Fatal(err)
	}
	defer directory.close()
	marker, err := lockVolume(directory)
	if err != nil {
		t.Fatal(err)
	}
	defer marker.Close()
	started := make(chan struct{}, 2)
	done := make(chan error, 2)
	for i, source := range []string{first, second} {
		go func() {
			started <- struct{}{}
			_, err := populateVolume(volume, source, mountSpec{owner: copyOwner([]string{"a", "b"}[i]), splitData: split})
			done <- err
		}()
	}
	<-started
	<-started
	select {
	case err := <-done:
		t.Fatalf("contender skipped the held volume lock: %v", err)
	case <-time.After(75 * time.Millisecond):
	}
	if err := marker.Close(); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		select {
		case err := <-done:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("copy did not finish after releasing the lock")
		}
	}
	data, count := volume, 3
	if split {
		data, count = filepath.Join(volume, volumeDataName), 2
		assertVolumeFile(t, volume, copyMarker, "done\n")
	}
	winner, err := os.ReadFile(filepath.Join(data, "shared"))
	if err != nil || string(winner) != "first" && string(winner) != "second" {
		t.Fatalf("unexpected winner %q, %v", winner, err)
	}
	assertVolumeFile(t, data, string(winner)+"-only", string(winner))
	entries, err := os.ReadDir(data)
	if err != nil || len(entries) != count {
		t.Fatalf("images were combined: %v, %v", entries, err)
	}
}

func TestVolumePublicationNeverReplacesDestination(t *testing.T) {
	root := t.TempDir()
	stagePath := filepath.Join(root, "stage")
	mustWrite(t, filepath.Join(stagePath, "file"), "staged image")
	mustWrite(t, filepath.Join(root, "file"), "external")
	volume, err := openCopyDirectory(root)
	if err != nil {
		t.Fatal(err)
	}
	defer volume.close()
	stage, err := volume.open("stage")
	if err != nil {
		t.Fatal(err)
	}
	defer stage.close()
	if err := renameIntoVolume(stage, volume, "file"); !errors.Is(err, os.ErrExist) {
		t.Fatalf("unexpected publication result: %v", err)
	}
	assertVolumeFile(t, stagePath, "file", "staged image")
	assertVolumeFile(t, root, "file", "external")
}

func TestVolumeCopyUpRefusesSymlinkAtStagingName(t *testing.T) {
	image, volume, other := t.TempDir(), t.TempDir(), t.TempDir()
	mustWrite(t, filepath.Join(image, "seed"), "image")
	mustWrite(t, filepath.Join(other, "sentinel"), "original")
	state := copyState{Phase: "staging", Owner: copyOwner("a"), Stage: copyStagePrefix + strings.Repeat("2", 32)}
	writeFixtureCopyState(t, volume, state)
	if err := os.Symlink(other, filepath.Join(volume, state.Stage)); err != nil {
		t.Fatal(err)
	}
	if _, err := populateVolume(volume, image, mountSpec{owner: state.Owner}); err == nil ||
		!strings.Contains(err.Error(), "without symlinks") {
		t.Fatalf("staging symlink was accepted: %v", err)
	}
	assertVolumeFile(t, other, "sentinel", "original")
	if entries, err := os.ReadDir(other); err != nil || len(entries) != 1 {
		t.Fatalf("directory outside the stage was changed: %v, %v", entries, err)
	}
}

func TestVolumeCopyUpRefusesSymbolicMarkerWithoutCreatingItsTarget(t *testing.T) {
	image, volume := t.TempDir(), t.TempDir()
	if err := os.Symlink("other", filepath.Join(volume, copyMarker)); err != nil {
		t.Fatal(err)
	}
	if _, err := populateVolume(volume, image, mountSpec{noCopy: true}); err == nil {
		t.Fatal("symbolic marker was accepted")
	}
	if _, err := os.Lstat(filepath.Join(volume, "other")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("marker symlink caused another entry to be created: %v", err)
	}
}

func TestCopyDirectoryChecksHeldStageAndMarkerIdentity(t *testing.T) {
	path := t.TempDir()
	root, err := openCopyDirectory(path)
	if err != nil {
		t.Fatal(err)
	}
	defer root.close()
	marker, err := lockVolume(root)
	if err != nil {
		t.Fatal(err)
	}
	defer marker.Close()
	stage, err := prepareCopyStage(root, marker, "stage", false)
	if err != nil {
		t.Fatal(err)
	}
	defer stage.close()
	if err := root.root.Rename("stage", "retained"); err != nil {
		t.Fatal(err)
	}
	if err := root.root.Mkdir("stage", 0o700); err != nil {
		t.Fatal(err)
	}
	if err := root.checkEntry("stage", stage.file, true); err == nil || !strings.Contains(err.Error(), "identity") {
		t.Fatalf("stage replacement was accepted: %v", err)
	}
	// Only the held directory can receive a handle-relative fixture write.
	if err := stage.root.WriteFile("anchored", []byte("original"), 0o600); err != nil {
		t.Fatal(err)
	}
	assertVolumeFile(t, path, "retained/anchored", "original")
	if _, err := root.root.Stat("stage/anchored"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("replacement directory received a write: %v", err)
	}
	if err := root.root.Rename(copyMarker, "retained-marker"); err != nil {
		t.Fatal(err)
	}
	if err := root.root.WriteFile(copyMarker, []byte("replacement"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := writeCopyState(root, marker, copyState{Phase: "done"}); err == nil || !strings.Contains(err.Error(), "identity") {
		t.Fatalf("marker replacement was accepted: %v", err)
	}
	assertVolumeFile(t, path, copyMarker, "replacement")
	assertVolumeFile(t, path, "retained-marker", "")
}

func TestVolumeCopyUpKeepsHardLinkFileHandlesBounded(t *testing.T) {
	const fixture = "OPSMARU_INIT_COPY_LIMIT_FIXTURE"
	if os.Getenv(fixture) == "" {
		// Lower the limit only in this fixture's process so the other tests
		// and the caller keep their existing limits.
		child := exec.Command(os.Args[0], "-test.run=^TestVolumeCopyUpKeepsHardLinkFileHandlesBounded$", "-test.v")
		child.Env = append(os.Environ(), fixture+"=1")
		if output, err := child.CombinedOutput(); err != nil {
			t.Fatalf("bounded hard-link copy: %v\n%s", err, output)
		}
		return
	}

	var limit syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &limit); err != nil {
		t.Fatal(err)
	}
	limit.Cur = min(limit.Cur, 64)
	if err := syscall.Setrlimit(syscall.RLIMIT_NOFILE, &limit); err != nil {
		t.Fatal(err)
	}

	image, volume := t.TempDir(), t.TempDir()
	if err := os.Mkdir(filepath.Join(image, "second"), 0o755); err != nil {
		t.Fatal(err)
	}
	const linkGroups int = 160
	for i := range linkGroups {
		name := fmt.Sprintf("data-%03d", i)
		first := filepath.Join(image, "first", name)
		mustWrite(t, first, name)
		if err := os.Link(first, filepath.Join(image, "second", name)); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := populateVolume(volume, image, mountSpec{owner: copyOwner("a")}); err != nil {
		t.Fatal(err)
	}
	for i := range linkGroups {
		name := fmt.Sprintf("data-%03d", i)
		first, err := os.Stat(filepath.Join(volume, "first", name))
		if err != nil {
			t.Fatal(err)
		}
		second, err := os.Stat(filepath.Join(volume, "second", name))
		if err != nil || !os.SameFile(first, second) {
			t.Fatalf("hard-link group %s lost its identity: %v", name, err)
		}
	}
}

func TestCopyHardLinkRefusesReplacedInodeAndSymlinkComponents(t *testing.T) {
	volume := t.TempDir()
	first := filepath.Join(volume, "first")
	file := filepath.Join(first, "file")
	saved := filepath.Join(first, "saved")
	mustWrite(t, file, "fixture source")
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	root, err := openCopyDirectory(volume)
	if err != nil {
		t.Fatal(err)
	}
	defer root.close()
	link := copiedLink{path: "first/file", identity: identifyFile(info)}
	opened, err := root.openHardLink(link)
	if err != nil {
		t.Fatal(err)
	}
	opened.Close()
	refuse := func() {
		t.Helper()
		if file, err := root.openHardLink(link); err == nil {
			file.Close()
			t.Fatal("changed hard-link path was accepted")
		}
	}
	if err := os.Rename(file, saved); err != nil {
		t.Fatal(err)
	}
	mustWrite(t, file, "different inode")
	refuse()
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("saved", file); err != nil {
		t.Fatal(err)
	}
	refuse()
	if err := os.Rename(saved, file); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(first, filepath.Join(volume, "renamed")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("renamed", first); err != nil {
		t.Fatal(err)
	}
	refuse()
	assertVolumeFile(t, volume, "renamed/file", "fixture source")
}

func writeFixtureCopyState(t *testing.T, volume string, state copyState) {
	t.Helper()
	data, err := json.Marshal(state)
	if err != nil {
		t.Fatal(err)
	}
	mustWrite(t, filepath.Join(volume, copyMarker), string(data))
}

func assertVolumeFile(t *testing.T, root, name, want string) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(root, name))
	if err != nil || string(data) != want {
		t.Fatalf("%s = %q, want %q, error %v", name, data, want, err)
	}
}
