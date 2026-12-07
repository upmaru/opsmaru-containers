package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"syscall"
	"time"
)

const (
	maxExitLines  = 512
	keepExitLines = 256
	exitLineLimit = 1024
	exitFileLimit = maxExitLines * exitLineLimit
)

type exitRecord struct {
	Version    int     `json:"version"`
	Run        uint32  `json:"run"`
	StartedAt  string  `json:"started_at"`
	FinishedAt string  `json:"finished_at"`
	ExitCode   int     `json:"exit_code"`
	Signal     *string `json:"signal"`
	OOMKilled  bool    `json:"oom_killed"`
}

type exitHistory struct {
	path    string
	lines   [][]byte
	size    int64
	lastRun uint32
}

func openExitHistory(path string) (*exitHistory, error) {
	history := &exitHistory{path: path}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if errors.Is(err, os.ErrNotExist) {
		return history, nil
	}
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() > exitFileLimit {
		return nil, errors.New("exit history must be a bounded regular file")
	}
	data, err := io.ReadAll(io.LimitReader(file, exitFileLimit+1))
	if err != nil {
		return nil, err
	}
	if len(data) > exitFileLimit {
		return nil, errors.New("exit history is too large")
	}

	// Only newline-terminated records are committed. A crash may leave a
	// partial final append, which is discarded without losing complete lines.
	end := bytes.LastIndexByte(data, '\n') + 1
	if len(data)-end >= exitLineLimit {
		return nil, errors.New("exit history has an oversized final line")
	}
	if err := history.loadLines(data[:end]); err != nil {
		return nil, err
	}
	if end < len(data) {
		if err := writeAtomic(path, data[:end]); err != nil {
			return nil, err
		}
	}
	return history, nil
}

func (history *exitHistory) loadLines(data []byte) error {
	lines := bytes.SplitAfter(data, []byte{'\n'})
	for _, line := range lines[:len(lines)-1] {
		if len(line) > exitLineLimit || len(history.lines) >= maxExitLines {
			return errors.New("exit history exceeds its line limits")
		}
		var record exitRecord
		if err := decodeStrict(line, &record); err != nil || !validExit(record, history.lastRun) {
			return errors.New("exit history contains an invalid or out-of-order record")
		}
		history.lines = append(history.lines, line)
		history.lastRun = record.Run
	}
	history.size = int64(len(data))
	return nil
}

func validExit(record exitRecord, previous uint32) bool {
	if record.Version != formatV2 || record.Run <= previous || record.ExitCode < 0 || record.ExitCode > 255 {
		return false
	}
	_, startErr := time.Parse(time.RFC3339Nano, record.StartedAt)
	_, finishErr := time.Parse(time.RFC3339Nano, record.FinishedAt)
	return startErr == nil && finishErr == nil
}

func (history *exitHistory) append(run RunRecord) error {
	if run.ExitCode == nil || run.FinishedAt == nil {
		return errors.New("cannot append an unfinished run")
	}
	record := exitRecord{
		Version: formatV2, Run: run.Run, StartedAt: run.StartedAt, FinishedAt: *run.FinishedAt,
		ExitCode: *run.ExitCode, Signal: run.Signal, OOMKilled: run.OOMKilled,
	}
	if !validExit(record, history.lastRun) {
		return errors.New("cannot append an invalid or out-of-order exit")
	}
	data, err := json.Marshal(record)
	if err != nil {
		return err
	}
	data = append(data, '\n')
	if len(data) > exitLineLimit {
		return errors.New("exit record exceeds its line limit")
	}

	lines := append(history.lines, data)
	switch {
	case len(lines) > maxExitLines:
		lines = lines[len(lines)-keepExitLines:]
		if err := writeAtomic(history.path, bytes.Join(lines, nil)); err != nil {
			return err
		}
		history.size = 0
		for _, line := range lines {
			history.size += int64(len(line))
		}
	case history.size == 0:
		if err := writeAtomic(history.path, data); err != nil {
			return err
		}
		history.size = int64(len(data))
	default:
		if err := history.appendLine(data); err != nil {
			return err
		}
		history.size += int64(len(data))
	}
	history.lines, history.lastRun = lines, record.Run
	return nil
}

func (history *exitHistory) appendLine(data []byte) error {
	file, err := os.OpenFile(history.path, os.O_WRONLY|os.O_APPEND|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Size() != history.size {
		return errors.New("exit history changed before append")
	}
	if _, err := file.Write(data); err != nil {
		// A partial tail is never appended to again by this supervisor.
		return err
	}
	return file.Sync()
}
