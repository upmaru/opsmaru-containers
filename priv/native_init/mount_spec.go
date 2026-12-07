package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"path"
	"strconv"
	"strings"
)

const (
	generatedFileLimit = 64 << 10
	mountLimit         = 256
	defaultShmSize     = 64 << 20
	defaultTmpfsMode   = 0o1777
	shmTarget          = "/dev/shm"
	volumeStagePrefix  = "/.opsmaru/mnt/"
)

var hostFileNames = []struct {
	key, basename string
}{
	{"hostname", "hostname"}, {"hosts", "hosts"}, {"resolv_conf", "resolv.conf"},
}

type generatedFile struct {
	basename string
	text     string
}

type mountSpec struct {
	kind, source, target, owner string
	readOnly, noCopy, splitData bool
	size                        int64
	mode                        uint32
}

func parseGeneratedFiles(data []byte) ([]generatedFile, error) {
	var wire map[string]*string
	if err := decodeStrict(data, &wire); err != nil {
		return nil, err
	}
	if wire == nil {
		return nil, errors.New("expected an object")
	}
	files := make([]generatedFile, 0, len(wire))
	for _, name := range hostFileNames {
		if content, present := wire[name.key]; present {
			if content == nil || len(*content) > generatedFileLimit || strings.ContainsRune(*content, 0) {
				return nil, fmt.Errorf("%s must be text up to %d bytes without NUL", name.key, generatedFileLimit)
			}
			files = append(files, generatedFile{basename: name.basename, text: *content})
			delete(wire, name.key)
		}
	}
	if len(wire) != 0 {
		return nil, errors.New("unknown generated file")
	}
	return files, nil
}

func parseMounts(data []byte) ([]mountSpec, error) {
	var wire []json.RawMessage
	if err := decodeStrict(data, &wire); err != nil {
		return nil, err
	}
	if wire == nil || len(wire) > mountLimit {
		return nil, fmt.Errorf("expected an array with at most %d mounts", mountLimit)
	}
	result := make([]mountSpec, 0, len(wire)+1)
	stage := make(map[string]bool)
	shm := false
	for _, raw := range wire {
		entry, err := parseMount(raw)
		if err != nil {
			return nil, err
		}
		for _, earlier := range result {
			if mountsOverlap(earlier.target, entry.target) {
				return nil, fmt.Errorf("mount targets %s and %s overlap", earlier.target, entry.target)
			}
		}
		if entry.source != "" {
			if stage[entry.source] {
				return nil, fmt.Errorf("duplicate volume stage %s", entry.source)
			}
			stage[entry.source] = true
		}
		shm = shm || entry.target == shmTarget
		result = append(result, entry)
	}
	if !shm {
		result = append(result, mountSpec{kind: "tmpfs", target: shmTarget, size: defaultShmSize, mode: defaultTmpfsMode})
	}
	return result, nil
}

func parseMount(data []byte) (mountSpec, error) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return mountSpec{}, err
	}
	for name, value := range fields {
		if string(value) == "null" {
			return mountSpec{}, fmt.Errorf("mount %s must not be null", name)
		}
	}
	var kind string
	if err := json.Unmarshal(fields["type"], &kind); err != nil {
		return mountSpec{}, errors.New("mount type must be volume or tmpfs")
	}
	spec := mountSpec{kind: kind}
	switch kind {
	case "volume":
		var wire struct {
			Type     string `json:"type"`
			Source   string `json:"source"`
			Target   string `json:"target"`
			Owner    string `json:"copy_owner"`
			ReadOnly bool   `json:"read_only"`
			NoCopy   bool   `json:"no_copy"`
			Layout   string `json:"layout"`
		}
		if err := decodeStrict(data, &wire); err != nil {
			return spec, err
		}
		n, staged := strings.CutPrefix(wire.Source, volumeStagePrefix)
		index, err := strconv.ParseUint(n, 10, 32)
		if !staged || err != nil || strconv.FormatUint(index, 10) != n {
			return spec, fmt.Errorf("invalid volume stage %q", wire.Source)
		}
		if (!wire.NoCopy || wire.Owner != "") && !validCopyOwner(wire.Owner) {
			return spec, errors.New("volume copy_owner must be a lowercase sha256 digest")
		}
		if _, present := fields["layout"]; present && wire.Layout != "split" {
			return spec, errors.New("volume layout must be split when supplied")
		}
		spec.splitData = wire.Layout == "split"
		spec.source, spec.target, spec.owner = wire.Source, wire.Target, wire.Owner
		spec.readOnly, spec.noCopy = wire.ReadOnly, wire.NoCopy
	case "tmpfs":
		var wire struct {
			Type   string  `json:"type"`
			Target string  `json:"target"`
			Size   int64   `json:"size"`
			Mode   *uint32 `json:"mode"`
		}
		if err := decodeStrict(data, &wire); err != nil {
			return spec, err
		}
		spec.target, spec.size, spec.mode = wire.Target, wire.Size, defaultTmpfsMode
		if wire.Mode != nil {
			spec.mode = *wire.Mode
		}
		if spec.size < 0 || spec.mode > 0o7777 {
			return spec, errors.New("invalid tmpfs size or permission mode")
		}
		if spec.target == shmTarget && spec.size == 0 {
			spec.size = defaultShmSize
		}
	default:
		return spec, errors.New("mount type must be volume or tmpfs")
	}
	if !validMountTarget(spec.target, spec.kind) {
		return spec, fmt.Errorf("invalid or reserved mount target %q", spec.target)
	}
	return spec, nil
}

func validCopyOwner(value string) bool {
	token, prefix := strings.CutPrefix(value, "sha256:")
	if !prefix || len(token) != 64 || token != strings.ToLower(token) {
		return false
	}
	_, err := hex.DecodeString(token)
	return err == nil
}

func validMountTarget(target, kind string) bool {
	if !path.IsAbs(target) || path.Clean(target) != target || target == "/" || strings.ContainsRune(target, 0) {
		return false
	}
	if target == shmTarget {
		return kind == "tmpfs"
	}
	for _, prefix := range []string{"/.opsmaru", "/proc", "/sys", "/dev"} {
		if belowMount(target, prefix) {
			return false
		}
	}
	if target == "/etc" {
		return false
	}
	for _, file := range hostFileNames {
		if belowMount(target, "/etc/"+file.basename) {
			return false
		}
	}
	return true
}

func mountsOverlap(a, b string) bool {
	return belowMount(a, b) || belowMount(b, a)
}

func belowMount(candidate, parent string) bool {
	return candidate == parent || strings.HasPrefix(candidate, parent+"/")
}
