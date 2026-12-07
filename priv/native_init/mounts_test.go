package main

import (
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/upmaru/opsmaru-containers/native_init/internal/dns"
)

func TestSpecV2MountsAndFiles(t *testing.T) {
	parse := func(version int, fields string) (Spec, error) {
		return parseSpec([]byte(fmt.Sprintf(`{"version":%d,"argv":["child"]%s}`, version, fields)))
	}
	for _, fields := range []string{`,"files":{}`, `,"mounts":[]`, `,"mounts":null`} {
		if _, err := parse(formatV1, fields); err == nil {
			t.Errorf("V1 accepted fields %s", fields)
		}
	}
	omitted, err := parse(formatV2, "")
	if err != nil || omitted.Files != nil || omitted.Mounts != nil {
		t.Fatalf("omitted fields activated mounts: %+v, %v", omitted, err)
	}
	defaults, err := parse(formatV2, `,"mounts":[]`)
	wantShm := mountSpec{kind: "tmpfs", target: shmTarget, size: defaultShmSize, mode: defaultTmpfsMode}
	if err != nil || !slices.Equal(defaults.Mounts, []mountSpec{wantShm}) {
		t.Fatalf("default shm: %+v, %v", defaults.Mounts, err)
	}
	configured, err := parse(formatV2, `,"files":{"resolv_conf":"nameserver 127.0.0.11\n","hostname":"one\n"},
		"mounts":[{"type":"volume","source":"/.opsmaru/mnt/0","target":"/data","no_copy":true,"read_only":true},
		{"type":"tmpfs","target":"/dev/shm","size":10485760,"mode":448}]`)
	if err != nil || len(configured.Mounts) != 2 || len(configured.Files) != 2 ||
		configured.Files[1] != (generatedFile{basename: "resolv.conf", text: "nameserver 127.0.0.11\n"}) ||
		configured.Mounts[0] != (mountSpec{kind: "volume", source: volumeStagePrefix + "0", target: "/data", noCopy: true, readOnly: true}) ||
		configured.Mounts[1] != (mountSpec{kind: "tmpfs", target: shmTarget, size: 10485760, mode: 0o700}) {
		t.Fatalf("configured fields: %+v, %v", configured, err)
	}
	for _, bad := range []string{
		`,"files":null`, `,"files":{"unknown":"data"}`, `,"files":{"hostname":null}`, `,"files":{"hosts":"x\u0000"}`,
		`,"mounts":null`, `,"mounts":[null]`, `,"mounts":[{"type":"tmpfs","target":"/","size":32}]`,
		`,"mounts":[{"type":"tmpfs","target":"/cache/../other"}]`, `,"mounts":[{"type":"tmpfs","target":"/cache","mode":4096}]`,
		`,"mounts":[{"type":"tmpfs","target":"/cache","size":-1}]`, `,"mounts":[{"type":"tmpfs","target":"/cache","read_only":true}]`,
		`,"mounts":[{"type":"tmpfs","target":"/cache","mode":null}]`,
		`,"mounts":[{"type":"tmpfs","target":"/proc/tree"}]`,
		`,"mounts":[{"type":"tmpfs","target":"/cache"},{"type":"tmpfs","target":"/cache/child"}]`,
		`,"mounts":[{"type":"volume","source":"/.opsmaru/mnt/0","target":"/data"}]`,
		`,"mounts":[{"type":"volume","source":"/.opsmaru/mnt/0","target":"/data","no_copy":true,"layout":"legacy"}]`,
		`,"mounts":[{"type":"volume","source":"/.opsmaru/mnt/0","target":"/data","no_copy":true,"layout":""}]`,
		`,"mounts":[{"type":"volume","source":"/.opsmaru/mnt/01","target":"/data","no_copy":true}]`,
		`,"mounts":[{"type":"volume","source":"/.opsmaru/mnt/0","target":"/dev/shm","no_copy":true}]`,
		`,"mounts":[{"type":"volume","source":"/.opsmaru/mnt/0","target":"/data","no_copy":true},
			{"type":"volume","source":"/.opsmaru/mnt/0","target":"/data2","no_copy":true}]`,
	} {
		if _, err := parse(formatV2, bad); err == nil {
			t.Errorf("accepted invalid fields %s", bad)
		}
	}
}

func TestMountSetupBeforeWorkloadAndDNS(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	stage := filepath.Join(root, volumeStagePrefix+"0")
	if err := os.MkdirAll(stage, 0o755); err != nil {
		t.Fatal(err)
	}
	mustWrite(t, filepath.Join(root, "etc", "hosts"), "image hosts")
	mustWrite(t, filepath.Join(root, "data", "initialize"), "image seed")
	if err := os.Symlink("/var/run/managed-resolver", filepath.Join(root, "etc", "resolv.conf")); err != nil {
		t.Fatal(err)
	}
	dnsFile := filepath.Join(paths.State, "dns.json")
	mustWrite(t, dnsFile, `{"version":1,"records":{}}`)
	mounter := &recordingMounts{root: root}
	writeSpec(t, root, map[string]any{
		"version": formatV2, "cwd": root,
		"argv":  []string{"/bin/sh", "-c", "test -f .opsmaru/state/resolv.conf && touch child-started"},
		"dns":   map[string]any{"upstreams": []string{}},
		"files": map[string]any{"hosts": "127.0.0.1 localhost\n", "resolv_conf": "nameserver 127.0.0.11\n"},
		"mounts": []map[string]any{
			{"type": "volume", "source": volumeStagePrefix + "0", "target": "/data", "read_only": true, "copy_owner": copyOwner("a")},
			{"type": "tmpfs", "target": "/tmp-cache", "size": 8192, "mode": 448},
		},
	})
	dnsCalled := false
	if code := runInitWithSetup(paths, hostSystem{}, func(records string, upstreams []netip.AddrPort) (*dns.Server, error) {
		dnsCalled = true
		if records != dnsFile || len(upstreams) != 0 || len(mounter.calls) != 6 {
			t.Fatalf("DNS began before mounts: %s, %v, %v", records, upstreams, mounter.calls)
		}
		return dns.Start(netip.MustParseAddrPort("127.0.0.1:0"), records, upstreams)
	}, mounter); code != 0 || !dnsCalled {
		t.Fatalf("mount and DNS startup: code=%d dns=%t", code, dnsCalled)
	}
	want := []string{"stage /.opsmaru/mnt/0", "bind /.opsmaru/mnt/0 /data true", "tmpfs /tmp-cache 8192 700",
		"tmpfs /dev/shm 67108864 1777", "bind /.opsmaru/state/hosts /etc/hosts false",
		"bind /.opsmaru/state/resolv.conf /var/run/managed-resolver false", "unmount /var/run/managed-resolver",
		"unmount /etc/hosts", "unmount /dev/shm", "unmount /tmp-cache", "unmount /data"}
	if !slices.Equal(mounter.calls, want) {
		t.Fatalf("mount sequence got %v, want %v", mounter.calls, want)
	}
	assertVolumeFile(t, stage, "initialize", "image seed")
	assertVolumeFile(t, paths.State, "hosts", "127.0.0.1 localhost\n")
	assertVolumeFile(t, paths.State, "resolv.conf", "nameserver 127.0.0.11\n")
	assertVolumeFile(t, root, "etc/hosts", "image hosts")
	assertVolumeFile(t, root, "child-started", "")
}

func TestSplitVolumePresentsAnEmptyPGDATAAndKeepsItsMarker(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	stage := filepath.Join(root, volumeStagePrefix+"0")
	pgdata := filepath.Join(root, "var/lib/postgresql/data")
	for _, dir := range []string{stage, pgdata} {
		if err := os.MkdirAll(dir, 0o750); err != nil {
			t.Fatal(err)
		}
	}
	spec, err := parseSpec([]byte(fmt.Sprintf(`{"version":2,"argv":["postgres"],"mounts":[{
		"type":"volume","source":"/.opsmaru/mnt/0","target":"/var/lib/postgresql/data",
		"layout":"split","copy_owner":%q,"read_only":true}]}`, copyOwner("a"))))
	if err != nil || !spec.Mounts[0].splitData {
		t.Fatalf("split volume spec: %+v, %v", spec, err)
	}
	mounter := &recordingMounts{root: root}
	cleanup, err := prepareMounts(paths, spec, mounter)
	if err != nil {
		t.Fatal(err)
	}
	cleanup()
	if !mounter.readOnly || mounter.boundDirectory == nil {
		t.Fatal("PGDATA did not bind from a held directory with its requested read-only mode")
	}
	dataPath := filepath.Join(stage, volumeDataName)
	data, err := os.Stat(dataPath)
	if err != nil || !os.SameFile(data, mounter.boundDirectory) {
		t.Fatalf("PGDATA used a different inode from %s: %v", dataPath, err)
	}
	if len(mounter.boundEntries) != 0 {
		t.Fatalf("initdb requires an entirely empty PGDATA, including dot files: %v", mounter.boundEntries)
	}
	assertVolumeFile(t, stage, copyMarker, "done\n")
	// Files the database writes must persist across a second start, while
	// transaction metadata stays next to the data directory.
	mustWrite(t, filepath.Join(dataPath, "PG_VERSION"), "17\n")
	mustWrite(t, filepath.Join(pgdata, "different-image-content"), "leave the database untouched")
	mounter.boundEntries = nil
	cleanup, err = prepareMounts(paths, spec, mounter)
	if err != nil {
		t.Fatal(err)
	}
	cleanup()
	if !slices.Equal(mounter.boundEntries, []string{"PG_VERSION"}) {
		t.Fatalf("reused PGDATA got entries %v", mounter.boundEntries)
	}
	assertVolumeFile(t, dataPath, "PG_VERSION", "17\n")
	assertVolumeFile(t, stage, copyMarker, "done\n")
}

func TestMountSetupFailureRecordsReasonAndKeepsWorkloadStopped(t *testing.T) {
	for _, check := range []struct{ state, failure, want string }{
		{"publishing", "", "interrupted publication"},
		{"", "/etc/hosts", "fixture mount failure"},
	} {
		t.Run(check.want, func(t *testing.T) {
			root := shortRoot(t)
			paths := testPaths(root)
			stage := filepath.Join(root, volumeStagePrefix+"0")
			mustWrite(t, filepath.Join(stage, "external"), "preserved")
			if check.state != "" {
				writeFixtureCopyState(t, stage, copyState{Phase: check.state, Owner: copyOwner("a"),
					Stage: copyStagePrefix + strings.Repeat("1", 32)})
			}
			writeSpec(t, root, map[string]any{
				"version": formatV2, "cwd": root, "argv": []string{"/bin/sh", "-c", "touch child-started"},
				"files": map[string]any{"hosts": "managed"},
				"dns":   map[string]any{"upstreams": []string{}},
				"mounts": []map[string]any{
					{"type": "volume", "source": volumeStagePrefix + "0", "target": "/data", "no_copy": true},
				},
			})
			mounter := &recordingMounts{root: root, failTarget: check.failure}
			code := runInitWithSetup(paths, hostSystem{}, func(string, []netip.AddrPort) (*dns.Server, error) {
				t.Fatal("mount failure allowed DNS startup")
				return nil, nil
			}, mounter)
			record, err := readRun(paths.Run)
			if code != 128 || err != nil || record.Pid != 0 || record.ExitCode == nil || *record.ExitCode != 128 ||
				record.Error == nil || !strings.Contains(*record.Error, check.want) {
				t.Fatalf("mount startup failure was not recorded: code %d, %+v, %v", code, record, err)
			}
			if _, err := os.Stat(filepath.Join(root, "child-started")); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("failed mount allowed workload start: %v", err)
			}
			if check.failure != "" && !slices.Equal(mounter.calls[len(mounter.calls)-2:], []string{"unmount /dev/shm", "unmount /data"}) {
				t.Fatalf("partial attachments were not unwound: %v", mounter.calls)
			}
			assertVolumeFile(t, stage, "external", "preserved")
		})
	}
}

func TestMountSetupRefusesAliasIntoControlPaths(t *testing.T) {
	root := t.TempDir()
	if err := os.Symlink("/.opsmaru/state", filepath.Join(root, "overlay")); err != nil {
		t.Fatal(err)
	}
	_, _, err := planMounts(root, Spec{Mounts: []mountSpec{{kind: "tmpfs", target: "/overlay"}}}, &recordingMounts{root: root})
	if err == nil || !strings.Contains(err.Error(), "reserved path") {
		t.Fatalf("alias into a reserved path accepted: %v", err)
	}
}

func TestGeneratedFileRewritesSameInodeAndRefusesLinkedSource(t *testing.T) {
	root := t.TempDir()
	generated := filepath.Join(root, "hosts")
	if err := writeGeneratedFile(generated, "original"); err != nil {
		t.Fatal(err)
	}
	before, err := os.Stat(generated)
	if err != nil {
		t.Fatal(err)
	}
	if err := writeGeneratedFile(generated, "new"); err != nil {
		t.Fatal(err)
	}
	after, err := os.Stat(generated)
	if err != nil || !os.SameFile(before, after) {
		t.Fatalf("in-place update changed inode: %v", err)
	}
	if err := os.Link(generated, filepath.Join(root, "another")); err != nil {
		t.Fatal(err)
	}
	if err := writeGeneratedFile(generated, "wrong"); err == nil {
		t.Fatal("generated file write accepted an external link")
	}
	assertVolumeFile(t, root, "another", "new")
}

type recordingMounts struct {
	root, failTarget string
	calls            []string
	boundDirectory   os.FileInfo
	boundEntries     []string
	readOnly         bool
}

func (m *recordingMounts) relative(name string) string {
	return strings.TrimPrefix(name, m.root)
}

func (m *recordingMounts) staged(source string) error {
	m.calls = append(m.calls, "stage "+m.relative(source))
	return nil
}

func (m *recordingMounts) bind(source, target string, readOnly bool) error {
	m.calls = append(m.calls, fmt.Sprintf("bind %s %s %t", m.relative(source), m.relative(target), readOnly))
	if m.relative(target) == m.failTarget {
		return errors.New("fixture mount failure")
	}
	return nil
}

func (m *recordingMounts) bindDirectory(source *os.File, target string, readOnly bool) error {
	info, err := source.Stat()
	if err != nil {
		return err
	}
	entries, err := source.Readdirnames(-1)
	if err != nil && !errors.Is(err, io.EOF) {
		return err
	}
	m.boundDirectory, m.boundEntries, m.readOnly = info, entries, readOnly
	return m.bind(source.Name(), target, readOnly)
}

func (m *recordingMounts) tmpfs(target string, size int64, mode uint32) error {
	m.calls = append(m.calls, fmt.Sprintf("tmpfs %s %d %o", m.relative(target), size, mode))
	return nil
}

func (m *recordingMounts) unmount(target string) error {
	m.calls = append(m.calls, "unmount "+m.relative(target))
	return nil
}
