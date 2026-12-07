package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"strings"
)

const (
	formatV1        = 1
	formatV2        = 2
	specLimit       = 1 << 20
	minLogSize      = 4096
	defaultLogSize  = 20 << 20
	defaultLogKeep  = 5
	maxDNSUpstreams = 3
)

var dnsListen = netip.MustParseAddrPort("127.0.0.11:53")

// Spec is the validated configuration from /.opsmaru/spec.json.
type Spec struct {
	Version     int             `json:"version"`
	Argv        []string        `json:"argv"`
	Env         []string        `json:"env"`
	Cwd         string          `json:"cwd"`
	User        string          `json:"user"`
	GroupAdd    []string        `json:"group_add"`
	Hostname    string          `json:"hostname"`
	StopSignal  string          `json:"stop_signal"`
	Log         LogSpec         `json:"log"`
	DNS         *DNSSpec        `json:"-"`
	Healthcheck *HealthSpec     `json:"-"`
	Restart     restartPolicy   `json:"-"`
	Files       []generatedFile `json:"-"`
	Mounts      []mountSpec     `json:"-"`

	TTY, OpenStdin, StdinOnce bool `json:"-"`
}

// DNSSpec contains the V2 resolver's ordered upstream endpoints.
type DNSSpec struct {
	Upstreams []netip.AddrPort
}

// LogSpec selects the log driver and its rotation.
type LogSpec struct {
	Driver   string `json:"driver"`
	MaxSize  int64  `json:"max_size"`
	MaxFiles int    `json:"max_files"`
}

func loadSpec(path string) (Spec, error) {
	data, err := readLimited(path, specLimit)
	if err != nil {
		return Spec{}, fmt.Errorf("read spec: %w", err)
	}
	return parseSpec(data)
}

func parseSpec(data []byte) (Spec, error) {
	var wire struct {
		Spec
		DNS         json.RawMessage `json:"dns"`
		Healthcheck json.RawMessage `json:"healthcheck"`
		Restart     json.RawMessage `json:"restart"`
		Files       json.RawMessage `json:"files"`
		Mounts      json.RawMessage `json:"mounts"`
		TTY         json.RawMessage `json:"tty"`
		OpenStdin   json.RawMessage `json:"open_stdin"`
		StdinOnce   json.RawMessage `json:"stdin_once"`
	}
	if err := decodeStrict(data, &wire); err != nil {
		return wire.Spec, fmt.Errorf("parse spec: %w", err)
	}
	spec := wire.Spec
	if err := spec.validate(); err != nil {
		return spec, err
	}
	for _, field := range []struct {
		name   string
		value  json.RawMessage
		target *bool
	}{
		{"tty", wire.TTY, &spec.TTY},
		{"open_stdin", wire.OpenStdin, &spec.OpenStdin},
		{"stdin_once", wire.StdinOnce, &spec.StdinOnce},
	} {
		if field.value == nil {
			continue
		}
		if spec.Version != formatV2 {
			return spec, fmt.Errorf("spec %s requires version 2", field.name)
		}
		if string(field.value) == "null" || json.Unmarshal(field.value, field.target) != nil {
			return spec, fmt.Errorf("spec %s must be a boolean", field.name)
		}
	}
	var err error
	if wire.DNS != nil {
		if spec.Version != formatV2 {
			return spec, errors.New("spec dns requires version 2")
		}
		spec.DNS, err = parseDNSSpec(wire.DNS)
		if err != nil {
			return spec, fmt.Errorf("spec dns: %w", err)
		}
	}
	if wire.Healthcheck != nil {
		if spec.Version != formatV2 {
			return spec, errors.New("spec healthcheck requires version 2")
		}
		spec.Healthcheck, err = parseHealthSpec(wire.Healthcheck)
		if err != nil {
			return spec, fmt.Errorf("spec healthcheck: %w", err)
		}
	}
	if wire.Restart != nil {
		if spec.Version != formatV2 {
			return spec, errors.New("spec restart requires version 2")
		}
		spec.Restart, err = parseRestart(wire.Restart)
		if err != nil {
			return spec, fmt.Errorf("spec restart: %w", err)
		}
	}
	if wire.Files != nil || wire.Mounts != nil {
		if spec.Version != formatV2 {
			return spec, errors.New("spec files and mounts require version 2")
		}
		if wire.Files != nil {
			spec.Files, err = parseGeneratedFiles(wire.Files)
			if err != nil {
				return spec, fmt.Errorf("spec files: %w", err)
			}
		}
		if wire.Mounts != nil {
			spec.Mounts, err = parseMounts(wire.Mounts)
			if err != nil {
				return spec, fmt.Errorf("spec mounts: %w", err)
			}
		}
	}
	return spec, nil
}

func parseDNSSpec(data []byte) (*DNSSpec, error) {
	var wire struct {
		Upstreams []netip.Addr `json:"upstreams"`
	}
	if err := decodeStrict(data, &wire); err != nil {
		return nil, err
	}
	if wire.Upstreams == nil || len(wire.Upstreams) > maxDNSUpstreams {
		return nil, fmt.Errorf("upstreams must be an array of no more than %d IP addresses", maxDNSUpstreams)
	}
	// An explicit empty array gives an internal-only network local DNS.
	spec := &DNSSpec{Upstreams: make([]netip.AddrPort, 0, len(wire.Upstreams))}
	for _, address := range wire.Upstreams {
		ip := address.Unmap()
		if !ip.IsValid() || ip.IsUnspecified() || ip.IsMulticast() || ip.Zone() != "" || ip == dnsListen.Addr() {
			return nil, fmt.Errorf("invalid DNS upstream IP address %s", address)
		}
		spec.Upstreams = append(spec.Upstreams, netip.AddrPortFrom(ip, 53))
	}
	return spec, nil
}

func decodeStrict(data []byte, target any) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(target); err != nil {
		return err
	}
	var trailing json.RawMessage
	if err := decoder.Decode(&trailing); err != io.EOF {
		return errors.New("trailing data")
	}
	return nil
}

func (spec *Spec) validate() error {
	if spec.Version != formatV1 && spec.Version != formatV2 {
		return fmt.Errorf("spec version %d is not supported", spec.Version)
	}
	if len(spec.Argv) == 0 || spec.Argv[0] == "" {
		return errors.New("spec argv is empty")
	}
	for _, arg := range spec.Argv {
		if strings.ContainsRune(arg, 0) {
			return errors.New("spec argv contains a NUL byte")
		}
	}
	for _, entry := range spec.Env {
		if entry == "" || strings.HasPrefix(entry, "=") || strings.ContainsRune(entry, 0) {
			return fmt.Errorf("spec env entry %q is invalid", entry)
		}
	}
	if spec.Cwd == "" {
		spec.Cwd = "/"
	}
	if !strings.HasPrefix(spec.Cwd, "/") {
		return fmt.Errorf("spec cwd %q is not absolute", spec.Cwd)
	}
	if strings.ContainsAny(spec.Hostname, "\x00/") || len(spec.Hostname) > 64 {
		return fmt.Errorf("spec hostname %q is invalid", spec.Hostname)
	}
	if spec.StopSignal == "" {
		spec.StopSignal = "SIGTERM"
	}
	if _, err := parseSignal(spec.StopSignal); err != nil {
		return fmt.Errorf("spec stop_signal: %w", err)
	}
	switch spec.Log.Driver {
	case "", "local", "json-file":
		spec.Log.Driver = "local"
	case "none":
	default:
		return fmt.Errorf("spec log driver %q is not supported", spec.Log.Driver)
	}
	if spec.Log.MaxSize == 0 {
		spec.Log.MaxSize = defaultLogSize
	}
	if spec.Log.MaxFiles == 0 {
		spec.Log.MaxFiles = defaultLogKeep
	}
	if spec.Log.MaxSize < minLogSize || spec.Log.MaxFiles < 1 || spec.Log.MaxFiles > 10000 {
		return errors.New("spec log rotation is out of range")
	}
	return nil
}

func readLimited(path string, limit int64) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("%s is larger than %d bytes", path, limit)
	}
	return data, nil
}
