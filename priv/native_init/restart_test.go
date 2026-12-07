package main

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/upmaru/opsmaru-containers/native_init/internal/dns"
)

func TestRestartSpecV2(t *testing.T) {
	for _, test := range []struct {
		wire string
		want restartPolicy
	}{
		{"{}", restartPolicy{}},
		{restartPolicyJSON("no", 0), restartPolicy{name: "no"}},
		{restartPolicyJSON("always", 0), restartPolicy{name: "always"}},
		{restartPolicyJSON("unless-stopped", 0), restartPolicy{name: "unless-stopped"}},
		{restartPolicyJSON("on-failure", 3), restartPolicy{name: "on-failure", max: 3}},
	} {
		spec, err := parseSpec([]byte(specWithRestart(formatV2, test.wire)))
		if err != nil || spec.Restart != test.want {
			t.Fatalf("restart %s: policy=%+v, err=%v", test.wire, spec.Restart, err)
		}
		if _, err := parseSpec([]byte(specWithRestart(formatV1, test.wire))); err == nil {
			t.Fatalf("V1 accepted restart %s", test.wire)
		}
	}
	for _, wire := range []string{
		"null",
		"{\"name\":null}",
		"[]",
		restartPolicyJSON("loop", 0),
		restartPolicyJSON("always", 2),
		restartPolicyJSON("on-failure", -1),
		"{\"name\":\"on-failure\",\"maximum_retry_count\":null}",
		"{\"name\":\"on-failure\",\"retry\":1}",
		"{\"name\":\"on-failure\",\"maximum_retry_count\":4294967296}",
	} {
		if _, err := parseSpec([]byte(specWithRestart(formatV2, wire))); err == nil {
			t.Errorf("accepted %s", wire)
		}
	}
}

func restartPolicyJSON(name string, count int) string {
	data, _ := json.Marshal(map[string]any{"name": name, "maximum_retry_count": count})
	return string(data)
}

func specWithRestart(version int, restart string) string {
	return fmt.Sprintf(`{"version":%d,"argv":["/bin/sh"],"restart":%s}`, version, restart)
}

func TestRestartManagerBackoffAndRetryLimit(t *testing.T) {
	manager := restartManager{policy: restartPolicy{name: "always"}}
	want := []time.Duration{100 * time.Millisecond, 200 * time.Millisecond, 400 * time.Millisecond, 800 * time.Millisecond,
		1600 * time.Millisecond, 3200 * time.Millisecond, 6400 * time.Millisecond, 12800 * time.Millisecond,
		25600 * time.Millisecond, 51200 * time.Millisecond, time.Minute, time.Minute}
	for i, delay := range want {
		if got := manager.next(0, time.Second, false, false); got != delay || manager.count != uint32(i+1) {
			t.Fatalf("attempt %d: delay=%s count=%d", i+1, got, manager.count)
		}
	}
	if delay := manager.next(0, 10*time.Second, false, false); delay != want[0] || manager.count != 13 {
		t.Fatalf("long run did not reset only backoff: delay=%s count=%d", delay, manager.count)
	}

	failed := restartManager{policy: restartPolicy{name: "on-failure", max: 2}}
	if failed.next(0, time.Second, false, false) != 0 || failed.count != 0 {
		t.Fatal("on-failure restarted a clean exit")
	}
	if failed.next(3, time.Millisecond, false, false) != want[0] ||
		failed.next(3, 10*time.Second, false, false) != want[0] ||
		failed.next(3, 10*time.Second, false, false) != 0 || failed.count != 2 {
		t.Fatal("failure retry limit did not survive a long run")
	}
	unlimited := restartManager{policy: restartPolicy{name: "on-failure"}}
	for range 20 {
		if unlimited.next(1, 0, false, false) == 0 {
			t.Fatal("zero retry count enforced a limit")
		}
	}
	unlessStopped := restartManager{policy: restartPolicy{name: "unless-stopped"}}
	if unlessStopped.next(0, 0, false, true) != 0 || unlessStopped.next(0, 0, false, false) == 0 {
		t.Fatal("unless-stopped did not distinguish an explicit signal from a workload exit")
	}
	if manager.next(1, 0, true, false) != 0 {
		t.Fatal("an intentional stop did not cancel always")
	}
}

func TestInitRestartsReuseSetupAndPersistRuns(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	mustWrite(t, filepath.Join(root, "etc", "hosts"), "image hosts")
	mustWrite(t, filepath.Join(paths.State, "dns.json"), "{\"version\":1,\"records\":{}}")
	mounter := &recordingMounts{root: root}
	script := `
count=0
if [ -f launches ]; then read -r count < launches; fi
count=$((count + 1))
printf '%s\n' "$count" > launches
printf 'run\n'
attempt=0
while [ "$attempt" -lt 150 ]; do
	if grep -q '"run":'"$count"',"status":"healthy"' .opsmaru/state/health.json 2>/dev/null; then
		exit 7
	fi
	attempt=$((attempt + 1))
	sleep 0.01
done
exit 19
`
	writeSpec(t, root, map[string]any{
		"version": formatV2, "cwd": root,
		"argv":        []string{"/bin/sh", "-c", script},
		"restart":     map[string]any{"name": "on-failure", "maximum_retry_count": 2},
		"healthcheck": map[string]any{"test": []string{"CMD", "/bin/sh", "-c", "exit 0"}, "interval": 1_000_000},
		"dns":         map[string]any{"upstreams": []string{}},
		"files":       map[string]any{"hosts": "127.0.0.1 localhost\n"},
	})

	dnsStarts := 0
	for launch := range 2 {
		code := runInitWithSetup(paths, hostSystem{}, func(path string, upstream []netip.AddrPort) (*dns.Server, error) {
			dnsStarts++
			return dns.Start(netip.MustParseAddrPort("127.0.0.1:0"), path, upstream)
		}, mounter)
		if code != 7 {
			data, _ := os.ReadFile(filepath.Join(paths.State, "health.json"))
			t.Fatalf("launch %d exited %d with health %s", launch, code, data)
		}
		record, err := readRun(paths.Run)
		last := uint32((launch + 1) * 3)
		if err != nil || record.Run != last || record.Restarting || record.RestartCount != 2 {
			t.Fatalf("launch %d: run=%+v err=%v", launch, record, err)
		}
		health := awaitHealth(t, filepath.Join(paths.State, "health.json"), func(record healthRecord) bool {
			return record.Run == last && record.Status == healthHealthy
		})
		if health.FailingStreak != 0 || len(health.Log) == 0 {
			t.Fatalf("last-run health %+v", health)
		}
	}
	if dnsStarts != 2 {
		t.Fatalf("DNS started %d times", dnsStarts)
	}
	mountOnce := []string{"bind /.opsmaru/state/hosts /etc/hosts false", "unmount /etc/hosts"}
	if !slices.Equal(mounter.calls, append(slices.Clone(mountOnce), mountOnce...)) {
		t.Fatalf("unexpected per-run mounts: %v", mounter.calls)
	}
	stdout, _, runs := output(t, root)
	if stdout != strings.Repeat("run\n", 6) || !slices.Equal(runs, []uint32{1, 2, 3, 4, 5, 6}) {
		t.Fatalf("logs stdout=%q runs=%v", stdout, runs)
	}
	exits := readExits(t, paths)
	for i, record := range exits {
		if record.Run != uint32(i+1) || record.ExitCode != 7 {
			t.Fatalf("exit %d: %+v", i, record)
		}
	}
	if len(exits) != 6 {
		t.Fatalf("recorded %d exits, want 6", len(exits))
	}
}

func TestInitStopCancelsBackoffWithoutNewRun(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{
		"version": formatV2,
		"argv":    []string{"/bin/sh", "-c", "exit 17"},
		"restart": map[string]any{"name": "on-failure", "maximum_retry_count": 4},
	})
	done := make(chan int, 1)
	go func() { done <- runInit(paths, hostSystem{}) }()
	waitFor(t, func() bool {
		record, err := readRun(paths.Run)
		return err == nil && record.Run == 3 && record.Restarting
	})
	if err := callControl(paths.Control, controlRequest{Op: "stop"}); err != nil {
		t.Fatal(err)
	}
	select {
	case code := <-done:
		if code != 17 {
			t.Fatalf("stop returned exit %d", code)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("stop did not cancel the delay")
	}
	record, err := readRun(paths.Run)
	if err != nil || record.Run != 3 || record.Restarting || record.RestartCount != 3 {
		t.Fatalf("cancelled record %+v, err=%v", record, err)
	}
	if exits := readExits(t, paths); len(exits) != 3 || exits[2].Run != 3 || exits[2].ExitCode != 17 {
		t.Fatalf("exit history after stop %+v", exits)
	}
}

func TestInitStopCancelsAlwaysWhileRunning(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{
		"version": formatV2, "cwd": root,
		"argv":    []string{"/bin/sh", "-c", "exec sleep 2"},
		"restart": map[string]any{"name": "always"},
	})
	done := make(chan int, 1)
	go func() { done <- runInit(paths, hostSystem{}) }()
	waitFor(t, func() bool { _, err := os.Stat(paths.Control); return err == nil })
	if err := callControl(paths.Control, controlRequest{Op: "stop"}); err != nil {
		t.Fatal(err)
	}
	select {
	case code := <-done:
		if code != 128+int(syscall.SIGTERM) {
			t.Fatalf("stop exit %d", code)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the stopped workload restarted")
	}
	record, err := readRun(paths.Run)
	if err != nil || record.Run != 1 || record.Restarting || record.RestartCount != 0 {
		t.Fatalf("stopped record %+v, err=%v", record, err)
	}
}

func TestRestartRecreatesRemovedWorkingDirectoryAndPreservesFiles(t *testing.T) {
	for _, replacement := range []bool{false, true} {
		t.Run(fmt.Sprintf("replace=%t", replacement), func(t *testing.T) {
			root := shortRoot(t)
			paths := testPaths(root)
			cwd := filepath.Join(root, "work")
			script := `
if [ -f "$1/started" ]; then
	printf 'new run\n' > restarted
	exit 0
fi
touch "$1/started"
cd /
rmdir "$1/work" || exit 71
if [ "$2" = file ]; then
	printf 'owned bytes\n' > "$1/work"
fi
exit 17
`
			mode := "missing"
			if replacement {
				mode = "file"
			}
			writeSpec(t, root, map[string]any{
				"version": formatV2, "cwd": cwd,
				"argv":    []string{"/bin/sh", "-c", script, "fixture", root, mode},
				"restart": map[string]any{"name": "on-failure", "maximum_retry_count": 1},
			})
			code := runInit(paths, hostSystem{})
			if replacement {
				data, err := os.ReadFile(cwd)
				record, recordErr := readRun(paths.Run)
				if code != 128 || err != nil || string(data) != "owned bytes\n" || recordErr != nil ||
					record.Pid != 0 || record.Error == nil || !strings.Contains(*record.Error, "is not a directory") {
					t.Fatalf("replacement: code=%d data=%q err=%v record=%+v record err=%v", code, data, err, record, recordErr)
				}
			} else {
				data, err := os.ReadFile(filepath.Join(cwd, "restarted"))
				if code != 0 || err != nil || string(data) != "new run\n" {
					t.Fatalf("recreated cwd: code=%d data=%q err=%v", code, data, err)
				}
			}
		})
	}
}

func TestRestartSignalsOnlyUnreapedOwnedGroupLeader(t *testing.T) {
	startFixture := func(args ...string) *os.Process {
		t.Helper()
		process, err := os.StartProcess("/bin/sh", append([]string{"sh", "-c"}, args...), &os.ProcAttr{
			Files: []*os.File{os.Stdin, os.Stdout, os.Stderr},
			Sys:   &syscall.SysProcAttr{Setpgid: true},
		})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			_ = process.Kill()
			_, _ = process.Wait()
		})
		return process
	}
	sentinel := startFixture("exec /bin/sleep 10")
	leader := startFixture("exit 17")
	waitFor(t, func() bool {
		pid, err := peekExitedChild()
		return err == nil && pid == leader.Pid
	})

	current := child{pid: leader.Pid, ownsGroup: true}
	signaled := false
	target, err := waitTarget(&current, func(group int, signal syscall.Signal) error {
		pid, err := peekExitedChild()
		if pid != leader.Pid || err != nil || group != -leader.Pid || signal != syscall.SIGKILL {
			t.Fatalf("signal without an owned waitable leader: pid=%d err=%v group=%d signal=%v", pid, err, group, signal)
		}
		signaled = true
		return nil
	})
	if err != nil || target != leader.Pid || !signaled || !current.groupSignalAttempted {
		t.Fatalf("target=%d err=%v signaled=%t state=%+v", target, err, signaled, current)
	}
	var status syscall.WaitStatus
	if pid, err := syscall.Wait4(target, &status, syscall.WNOHANG, nil); err != nil || pid != leader.Pid || status.ExitStatus() != 17 {
		t.Fatalf("did not reap owned leader: pid=%d err=%v status=%d", pid, err, status)
	}
	_ = leader.Release()
	if pid, err := peekExitedChild(); err != nil || pid != 0 {
		t.Fatalf("leader still waitable: pid=%d err=%v", pid, err)
	}

	// A numeric ID can now point at another process group. Model that
	// reuse while an actual unrelated group is still running.
	current = child{pid: sentinel.Pid, exited: true, ownsGroup: true}
	target, err = waitTarget(&current, func(group int, signal syscall.Signal) error {
		t.Fatalf("attempted stale signal %v to group %d", signal, group)
		return nil
	})
	if err != nil || target != -1 {
		t.Fatalf("ordinary next wait: target=%d err=%v", target, err)
	}
	if err := syscall.Kill(sentinel.Pid, 0); err != nil {
		t.Fatalf("sentinel group changed: %v", err)
	}
}

func TestInitFailedRelaunchIsTerminal(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	executable := filepath.Join(root, "self-removing")
	mustWrite(t, executable, "#!/bin/sh\nrm \"$0\"\nexit 12\n")
	if err := os.Chmod(executable, 0o700); err != nil {
		t.Fatal(err)
	}
	writeSpec(t, root, map[string]any{
		"version": formatV2,
		"argv":    []string{executable},
		"restart": map[string]any{"name": "always"},
	})
	if code := runInit(paths, hostSystem{}); code != 127 {
		t.Fatalf("failed restart exit %d", code)
	}
	record, err := readRun(paths.Run)
	if err != nil || record.Run != 2 || record.RestartCount != 1 || record.Restarting ||
		record.Error == nil || record.Pid != 0 {
		t.Fatalf("failed restart run %+v, err=%v", record, err)
	}
	if exits := readExits(t, paths); len(exits) != 1 || exits[0].ExitCode != 12 {
		t.Fatalf("failed exec was reported as an exited child: %+v", exits)
	}
}

func TestInitCleansOnlyItsPreviousWorkloadGroup(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	script := `
if [ -f first-child ]; then
	read -r previous < first-child
	if kill -0 "$previous" 2>/dev/null; then exit 9; fi
	exit 0
fi
sleep 5 &
printf '%s\n' "$!" > first-child
exit 8
`
	writeSpec(t, root, map[string]any{
		"version": formatV2, "cwd": root,
		"argv":    []string{"/bin/sh", "-c", script},
		"restart": map[string]any{"name": "on-failure", "maximum_retry_count": 1},
	})
	if got := runInit(paths, hostSystem{}); got != 0 {
		t.Fatalf("next run saw a surviving child or was blocked: %d", got)
	}
	if exits := readExits(t, paths); len(exits) != 2 || exits[0].ExitCode != 8 || exits[1].ExitCode != 0 {
		t.Fatalf("process group fixture exits %+v", exits)
	}
}

func readExits(t *testing.T, paths Paths) []exitRecord {
	t.Helper()
	history, err := openExitHistory(filepath.Join(paths.State, "exits.log"))
	if err != nil {
		t.Fatal(err)
	}
	exits := make([]exitRecord, 0, len(history.lines))
	for _, line := range history.lines {
		var record exitRecord
		if err := json.Unmarshal(line, &record); err != nil {
			t.Fatal(err)
		}
		exits = append(exits, record)
	}
	return exits
}
