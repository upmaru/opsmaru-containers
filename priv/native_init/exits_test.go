package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestExitHistoryCompactsRetainsAndRecoversPartialAppend(t *testing.T) {
	path := filepath.Join(t.TempDir(), "exits.log")
	started := timestamp(time.Unix(100, 4))
	finished := timestamp(time.Unix(101, 5))
	var existing bytes.Buffer
	for run := uint32(1); run <= maxExitLines; run++ {
		record := exitRecord{Version: formatV2, Run: run, StartedAt: started, FinishedAt: finished, ExitCode: 7}
		if err := json.NewEncoder(&existing).Encode(record); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(path, existing.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	history, err := openExitHistory(path)
	if err != nil {
		t.Fatal(err)
	}
	for run := uint32(maxExitLines + 1); run <= maxExitLines+2; run++ {
		record := RunRecord{Version: formatV2, Run: run, StartedAt: started, FinishedAt: &finished, ExitCode: ptr(7)}
		if err := history.append(record); err != nil {
			t.Fatal(err)
		}
	}
	// Imitate a crash part way through the last append.
	tail, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tail.WriteString("{\"version\":2,\"run\":"); err != nil {
		t.Fatal(err)
	}
	if err := tail.Close(); err != nil {
		t.Fatal(err)
	}

	history, err = openExitHistory(path)
	if err != nil || history.lastRun != maxExitLines+2 || len(history.lines) != keepExitLines+1 {
		t.Fatalf("reopened history %+v err=%v", history, err)
	}
	var first exitRecord
	if err := json.Unmarshal(history.lines[0], &first); err != nil || first.Run != maxExitLines+2-keepExitLines {
		t.Fatalf("first retained %+v err=%v", first, err)
	}

	data, err := os.ReadFile(path)
	if err != nil || len(data) != int(history.size) || data[len(data)-1] != '\n' {
		t.Fatalf("partial append was not removed: len=%d err=%v", len(data), err)
	}
	if info, err := os.Stat(path); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("exit history mode changed: info=%v err=%v", info, err)
	}
}

func TestExitHistoryRejectsDamageBeforeLastLine(t *testing.T) {
	path := filepath.Join(t.TempDir(), "exits.log")
	contents := bytes.Repeat([]byte{'a'}, exitLineLimit+2)
	contents = append(contents, '\n')
	if err := os.WriteFile(path, contents, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := openExitHistory(path); err == nil {
		t.Fatal("damaged complete record was accepted")
	}
	got, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(got, contents) {
		t.Fatalf("damaged history was replaced: %v", err)
	}
}

func TestV1DoesNotCreateExitHistory(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{"argv": []string{"/bin/sh", "-c", "exit 4"}})
	if got := runInit(paths, hostSystem{}); got != 4 {
		t.Fatalf("V1 exit %d", got)
	}
	if _, err := os.Stat(filepath.Join(paths.State, "exits.log")); !os.IsNotExist(err) {
		t.Fatalf("V1 touched exit history: %v", err)
	}
}
