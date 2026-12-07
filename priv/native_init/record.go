package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"
)

const recordLimit = 64 << 10

// RunRecord is the normalized /.opsmaru/state/run.json.
type RunRecord struct {
	Version    int     `json:"version"`
	Run        uint32  `json:"run"`
	Pid        int     `json:"pid,omitempty"`
	StartedAt  string  `json:"started_at"`
	FinishedAt *string `json:"finished_at"`
	ExitCode   *int    `json:"exit_code"`
	Signal     *string `json:"signal"`
	OOMKilled  bool    `json:"oom_killed"`
	Error      *string `json:"error"`

	Restarting    bool   `json:"-"`
	RestartCount  uint32 `json:"-"`
	AttachTimeout bool   `json:"-"`
}

// V2-only fields are serialized separately to keep the original V1 wire shape.
type runRecordV2 struct {
	RunRecord
	Restarting    json.RawMessage `json:"restarting"`
	RestartCount  json.RawMessage `json:"restart_count"`
	AttachTimeout json.RawMessage `json:"attach_timeout"`
}

func readRun(path string) (RunRecord, error) {
	data, err := readLimited(path, recordLimit)
	if err != nil {
		return RunRecord{}, err
	}
	return parseRun(data)
}

func parseRun(data []byte) (RunRecord, error) {
	var record RunRecord
	if err := json.Unmarshal(data, &record); err != nil {
		return RunRecord{}, err
	}
	switch record.Version {
	case formatV1:
		return record, nil
	case formatV2:
		return parseRunV2(data)
	default:
		return RunRecord{}, fmt.Errorf("run record version %d is not supported", record.Version)
	}
}

func parseRunV2(data []byte) (RunRecord, error) {
	var wire runRecordV2
	if err := decodeStrict(data, &wire); err != nil {
		return RunRecord{}, err
	}
	if wire.Run == 0 {
		return RunRecord{}, errors.New("run record number must be positive")
	}
	record := wire.RunRecord
	for _, field := range []struct {
		name   string
		data   json.RawMessage
		target any
	}{
		{"restarting", wire.Restarting, &record.Restarting},
		{"restart_count", wire.RestartCount, &record.RestartCount},
		{"attach_timeout", wire.AttachTimeout, &record.AttachTimeout},
	} {
		if field.data == nil {
			continue
		}
		if string(field.data) == "null" {
			return RunRecord{}, fmt.Errorf("run record %s cannot be null", field.name)
		}
		if err := json.Unmarshal(field.data, field.target); err != nil {
			return RunRecord{}, fmt.Errorf("run record %s: %w", field.name, err)
		}
	}
	return record, nil
}

// writeRun replaces the record atomically: a synced temporary file is renamed
// over it, and the directory is synced so the rename survives a crash.
func writeRun(path string, record RunRecord) error {
	var wire any = record
	switch record.Version {
	case formatV1:
	case formatV2:
		wire = runRecordV2{
			RunRecord:     record,
			Restarting:    strconv.AppendBool(nil, record.Restarting),
			RestartCount:  strconv.AppendUint(nil, uint64(record.RestartCount), 10),
			AttachTimeout: strconv.AppendBool(nil, record.AttachTimeout),
		}
	default:
		return fmt.Errorf("run record version %d is not supported", record.Version)
	}
	data, err := json.Marshal(wire)
	if err != nil {
		return err
	}
	return writeAtomic(path, append(data, '\n'))
}

func writeAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	temp, err := os.CreateTemp(dir, ".run-*.tmp")
	if err != nil {
		return err
	}
	name := temp.Name()
	defer os.Remove(name)
	if _, err := temp.Write(data); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Chmod(0o600); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Sync(); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	if err := os.Rename(name, path); err != nil {
		return err
	}
	return syncDir(dir)
}

func syncDir(dir string) error {
	handle, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer handle.Close()
	return handle.Sync()
}

func timestamp(t time.Time) string {
	return t.UTC().Format(time.RFC3339Nano)
}

func ptr[T any](value T) *T { return &value }
