package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestSpecV2Healthcheck(t *testing.T) {
	parse := func(version int, health string) (*HealthSpec, error) {
		data := fmt.Sprintf(`{"version":%d,"argv":["child"]%s}`, version, health)
		spec, err := parseSpec([]byte(data))
		return spec.Healthcheck, err
	}
	if _, err := parse(formatV1, `,"healthcheck":{"test":["NONE"]}`); err == nil {
		t.Fatal("version 1 accepted a healthcheck")
	}
	for _, omitted := range []string{"", `,"healthcheck":{"test":["NONE"]}`} {
		if spec, err := parse(formatV2, omitted); err != nil || spec != nil {
			t.Fatalf("disabled healthcheck: %+v, %v", spec, err)
		}
	}
	defaults, err := parse(formatV2, `,"healthcheck":{"test":["CMD","check","literal value",""]}`)
	if err != nil || !slices.Equal(defaults.Argv, []string{"check", "literal value", ""}) ||
		defaults.Interval != 30*time.Second || defaults.Timeout != 30*time.Second || defaults.Retries != 3 ||
		defaults.StartPeriod != 0 || defaults.StartInterval != 5*time.Second {
		t.Fatalf("healthcheck defaults: %+v, %v", defaults, err)
	}
	custom, err := parse(formatV2, `,"healthcheck":{"test":["CMD-SHELL","exit 7"],"interval":2000000,
		"timeout":3000000,"retries":2,"start_period":4000000,"start_interval":1000000}`)
	if err != nil || !slices.Equal(custom.Argv, []string{"/bin/sh", "-c", "exit 7"}) ||
		custom.Interval != 2*time.Millisecond || custom.Timeout != 3*time.Millisecond || custom.Retries != 2 ||
		custom.StartPeriod != 4*time.Millisecond || custom.StartInterval != time.Millisecond {
		t.Fatalf("explicit healthcheck: %+v, %v", custom, err)
	}
	for _, bad := range []string{
		`null`, `{}`, `{"test":[null,"true"]}`, `{"test":["NONE","true"]}`, `{"test":["UNKNOWN","true"]}`,
		`{"test":["CMD"]}`, `{"test":["CMD",""]}`, `{"test":["CMD","x",null]}`, `{"test":["CMD","x\u0000"]}`,
		`{"test":["CMD-SHELL"]}`, `{"test":["CMD","x"],"timeout":999999}`, `{"test":["CMD","x"],"interval":-1}`,
		`{"test":["CMD","x"],"start_interval":"100ms"}`, `{"test":["CMD","x"],"retries":-1}`,
		`{"test":["CMD","x"],"start_period":null}`, `{"test":["CMD","x"],"retries":null}`,
		`{"test":["CMD","x"],"timeout":9223372036854775808}`, `{"test":["CMD","x"],"extra":true}`,
	} {
		if _, err := parse(formatV2, `,"healthcheck":`+bad); err == nil {
			t.Errorf("accepted invalid healthcheck %s", bad)
		}
	}
}

func TestHealthStateMachineAndCadence(t *testing.T) {
	started := time.Date(2026, 12, 7, 0, 1, 0, 0, time.UTC)
	spec := HealthSpec{Interval: 30 * time.Second, Timeout: 6 * time.Second, Retries: 2,
		StartPeriod: 10 * time.Second, StartInterval: 3 * time.Second}
	record := healthRecord{Run: 1, Status: healthStarting}
	if got := record.delay(spec, 0); got != 3*time.Second {
		t.Fatalf("initial start-period delay is %s", got)
	}
	if got := record.delay(spec, 9*time.Second); got != time.Second {
		t.Fatalf("delay approaching end of start period is %s", got)
	}
	if got := record.delay(spec, 10*time.Second); got != 30*time.Second {
		t.Fatalf("delay at end of start period is %s", got)
	}
	for i, step := range []struct {
		starts, ends int
		code         int
		status       string
		failures     int
	}{
		{3, 4, 1, healthStarting, 0},
		{8, 12, -1, healthStarting, 0}, // The probe began during the grace period.
		{12, 13, 1, healthStarting, 1},
		{13, 14, 2, healthUnhealthy, 2},
		{14, 15, 137, healthUnhealthy, 3},
		{15, 16, 0, healthHealthy, 0},
		{16, 17, 1, healthHealthy, 1},
	} {
		result := healthResult{Start: started.Add(time.Duration(step.starts) * time.Second),
			End: started.Add(time.Duration(step.ends) * time.Second), ExitCode: step.code, Output: strconv.Itoa(i)}
		record.add(spec, started, result)
		if record.Status != step.status || record.FailingStreak != step.failures {
			t.Fatalf("step %d -> %q with %d failures", i, record.Status, record.FailingStreak)
		}
	}
	if len(record.Log) != 5 || record.Log[0].Output != "2" || record.Log[4].Output != "6" {
		t.Fatalf("unexpected retained history %+v", record.Log)
	}
	boundary := healthRecord{Status: healthStarting}
	boundary.add(spec, started, healthResult{Start: started.Add(spec.StartPeriod), ExitCode: 1})
	if boundary.FailingStreak != 1 {
		t.Fatal("failure at end of start period was ignored")
	}
	early := healthRecord{Status: healthStarting}
	early.add(spec, started, healthResult{Start: started.Add(time.Second), ExitCode: 0})
	if got := early.delay(spec, time.Second); got != spec.Interval {
		t.Fatalf("success during grace period kept short cadence %s", got)
	}
	early.add(spec, started, healthResult{Start: started.Add(2 * time.Second), ExitCode: 1})
	if early.Status != healthHealthy || early.FailingStreak != 1 {
		t.Fatalf("failure after first success was ignored: %+v", early)
	}
}

func TestHealthOutputBoundAndRecordEncoding(t *testing.T) {
	var output healthOutput
	exact := bytes.Repeat([]byte{0}, 4096)
	if n, err := output.Write(exact); n != len(exact) || err != nil || output.String() != string(exact) {
		t.Fatal("exact-size output was truncated")
	}
	if n, err := output.Write([]byte("more")); n != 4 || err != nil || output.String() != string(exact)+"..." {
		t.Fatal("overflow lost the truncated-output marker")
	}
	path := filepath.Join(t.TempDir(), "health.json")
	// Bound the entire record with five maximally escaped captures and the
	// timeout diagnostic for the largest duration representable in the spec.
	timeoutOutput := fmt.Sprintf("Health check exceeded timeout (%v): %s", time.Duration(1<<63-1), output.String())
	m := healthMonitor{path: path, record: healthRecord{Version: formatV2, Run: 1, Status: healthUnhealthy}}
	for range healthHistoryLimit {
		m.record.Log = append(m.record.Log, healthResult{Start: time.Now(), End: time.Now(), ExitCode: -1, Output: timeoutOutput})
	}
	m.writeRecord()
	data, err := readLimited(path, healthRecordLimit)
	if err != nil || len(data) <= recordLimit {
		t.Fatalf("worst-case escaped output: length %d, err %v", len(data), err)
	}
	var record healthRecord
	if err := json.Unmarshal(data, &record); err != nil || len(record.Log) != healthHistoryLimit ||
		record.Log[0].Output != timeoutOutput {
		t.Fatalf("health record did not preserve escaped raw output: %v", err)
	}
	data, err = json.Marshal(healthResult{Output: "one\xfftwo"})
	if err != nil || !bytes.Contains(data, []byte(`one\ufffdtwo`)) {
		t.Fatalf("invalid UTF-8 encoding: %s, %v", data, err)
	}
}

func TestHealthStartIntervalLongerThanGracePeriod(t *testing.T) {
	spec := HealthSpec{Interval: 30 * time.Second, StartInterval: 5 * time.Second, StartPeriod: time.Second}
	record := healthRecord{Status: healthStarting}
	for _, check := range []struct{ elapsed, want time.Duration }{
		{0, time.Second},
		{950 * time.Millisecond, 50 * time.Millisecond},
		{time.Second, 30 * time.Second},
	} {
		if delay := record.delay(spec, check.elapsed); delay != check.want {
			t.Errorf("at %s got delay %s, want %s", check.elapsed, delay, check.want)
		}
	}
}

func TestHealthOutputDrainIsBoundedWithAnOpenWriter(t *testing.T) {
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	defer writer.Close()
	if _, err := writer.WriteString("before exit"); err != nil {
		t.Fatal(err)
	}
	probe := healthProbe{reader: reader, captured: captureHealthOutput(reader)}
	done := make(chan string, 1)
	go func() { done <- probe.output() }()
	select {
	case out := <-done:
		if out != "before exit" {
			t.Fatalf("unexpected output %q", out)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("held writer blocked health output collection")
	}
}

func TestInitHealthRunsWithWorkloadContextAndResetsPerRun(t *testing.T) {
	root := shortRoot(t)
	probe := filepath.Join(root, "health-cmd")
	mustWrite(t, probe, `#!/bin/sh
if read -r ignored; then exit 12; fi
printf 'uid=%s gid=%s cwd=%s HOME=%s arg=%s custom=%s parent=%s\n' "$(id -u)" "$(id -g)" "$(pwd -P)" "$HOME" "$1" "$PROBE_ENV" "${PROBE_PARENT-unset}"
printf 'from stderr' >&2
`)
	if err := os.Chmod(probe, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PROBE_PARENT", "excluded")
	stop := startHealthFixture(t, root, map[string]any{
		"env": []string{"PATH=" + root + ":/usr/bin:/bin", "HOME=/configured", "PROBE_ENV=image value"},
		"healthcheck": map[string]any{"test": []string{"CMD", "health-cmd", "$literal;value"},
			"interval": 30 * time.Millisecond},
	})
	path := filepath.Join(testPaths(root).State, "health.json")
	health := awaitHealth(t, path, func(record healthRecord) bool { return len(record.Log) >= 2 })
	canonicalRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		t.Fatal(err)
	}
	want := fmt.Sprintf("uid=%d gid=%d cwd=%s HOME=/configured arg=$literal;value custom=image value parent=unset\nfrom stderr",
		os.Geteuid(), os.Getegid(), canonicalRoot)
	if health.Version != formatV2 || health.Run != 1 || health.Status != healthHealthy || health.FailingStreak != 0 ||
		health.Log[0].Output != want || health.Log[0].ExitCode != 0 {
		t.Fatalf("unexpected health result %+v, expected output %q", health, want)
	}
	if gap := health.Log[1].Start.Sub(health.Log[0].End); gap < 30*time.Millisecond {
		t.Fatalf("second probe overlapped or ignored interval: %s", gap)
	}
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("unexpected health record permissions %v, %v", info, err)
	}
	if code := stop(); code != 7 {
		t.Fatalf("workload exit changed to %d", code)
	}
	if stdout, stderr, _ := output(t, root); stdout != "main-output\n" || stderr != "" {
		t.Fatalf("probe output entered application logs: %q %q", stdout, stderr)
	}
	stop = startHealthFixture(t, root, map[string]any{
		"healthcheck": map[string]any{"test": []string{"CMD-SHELL", "exit 0"}, "interval": time.Hour},
	})
	health = awaitHealth(t, path, func(record healthRecord) bool { return record.Run == 2 })
	if health.Status != healthStarting || health.FailingStreak != 0 || health.Log == nil || len(health.Log) != 0 {
		t.Fatalf("health did not reset for new run: %+v", health)
	}
	if code := stop(); code != 7 {
		t.Fatalf("second workload exit changed to %d", code)
	}
}

func TestInitHealthDisabledHasNoEffects(t *testing.T) {
	for _, spec := range []map[string]any{
		{"version": formatV1}, {"version": formatV2},
		{"version": formatV2, "healthcheck": map[string]any{"test": []string{"NONE"}}},
	} {
		root := shortRoot(t)
		paths := testPaths(root)
		spec["argv"] = []string{"/bin/sh", "-c", "exit 0"}
		writeSpec(t, root, spec)
		if code := runInit(paths, hostSystem{}); code != 0 {
			t.Fatalf("disabled healthcheck prevented workload start, code %d", code)
		}
		if _, err := os.Stat(filepath.Join(paths.State, "health.json")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("disabled healthcheck wrote a record: %v", err)
		}
	}
}

func TestInitHealthProbeTimeoutAndShutdownReapOwnedGroups(t *testing.T) {
	for _, timeout := range []time.Duration{150 * time.Millisecond, time.Hour} {
		t.Run(timeout.String(), func(t *testing.T) {
			root := shortRoot(t)
			stop := startHealthFixture(t, root, map[string]any{
				"healthcheck": map[string]any{"test": []string{"CMD-SHELL", `
/bin/sleep 20 &
printf 'probe output'
printf '%s %s' "$$" "$!" > probe-pids.tmp && mv probe-pids.tmp probe-pids
wait`}, "interval": 300 * time.Millisecond, "timeout": timeout, "retries": 1},
			})
			path := filepath.Join(testPaths(root).State, "health.json")
			var pids []int
			waitFor(t, func() bool {
				data, err := os.ReadFile(filepath.Join(root, "probe-pids"))
				if errors.Is(err, os.ErrNotExist) {
					return false
				}
				if err != nil {
					t.Fatal(err)
				}
				for _, raw := range strings.Fields(string(data)) {
					pid, err := strconv.Atoi(raw)
					if err != nil || pid < 2 {
						t.Fatalf("invalid fixture PID %q", raw)
					}
					pids = append(pids, pid)
				}
				return len(pids) == 2
			})
			if timeout < time.Second {
				health := awaitHealth(t, path, func(record healthRecord) bool { return len(record.Log) == 1 })
				result := health.Log[0]
				if result.ExitCode != -1 || health.Status != healthUnhealthy || result.End.Sub(result.Start) < timeout ||
					result.Output != "Health check exceeded timeout (150ms): probe output" {
					t.Fatalf("unexpected timeout result %+v and status %s", result, health.Status)
				}
			}
			if code := stop(); code != 7 {
				t.Fatalf("health probe affected main exit code %d", code)
			}
			for _, pid := range pids {
				waitFor(t, func() bool { return errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) })
			}
			if timeout >= time.Second {
				health := awaitHealth(t, path, func(record healthRecord) bool { return record.Run != 0 })
				if health.Status != healthStarting || len(health.Log) != 0 {
					t.Fatalf("interrupted probe recorded as a result: %+v", health)
				}
			}
		})
	}
}

func TestInitHealthLaunchFailureIsAProbeResult(t *testing.T) {
	root := shortRoot(t)
	startHealthFixture(t, root, map[string]any{
		"healthcheck": map[string]any{"test": []string{"CMD", "no-such-health-check"},
			"interval": 25 * time.Millisecond, "retries": 1},
	})
	health := awaitHealth(t, filepath.Join(testPaths(root).State, "health.json"), func(record healthRecord) bool {
		return len(record.Log) > 0
	})
	if health.Status != healthUnhealthy || health.Log[0].ExitCode != -1 ||
		!strings.Contains(health.Log[0].Output, "executable file not found") {
		t.Fatalf("unexpected launch failure result %+v", health)
	}
}

func TestInitHealthTimeoutKeepsSaturatedCapture(t *testing.T) {
	root := shortRoot(t)
	startHealthFixture(t, root, map[string]any{
		"healthcheck": map[string]any{"test": []string{"CMD-SHELL", `head -c 4097 /dev/zero; exec /bin/sleep 20`},
			"interval": 25 * time.Millisecond, "timeout": 300 * time.Millisecond, "retries": 1},
	})
	record := awaitHealth(t, filepath.Join(testPaths(root).State, "health.json"), func(record healthRecord) bool {
		return len(record.Log) > 0
	})
	got := record.Log[0]
	want := "Health check exceeded timeout (300ms): " + strings.Repeat("\x00", 4096) + "..."
	if got.ExitCode != -1 || record.Status != healthUnhealthy || got.Output != want {
		t.Fatalf("timeout capture: code=%d status=%s output bytes=%d, want code=-1 status=unhealthy output bytes=%d",
			got.ExitCode, record.Status, len(got.Output), len(want))
	}
}

func TestInitHealthShellRecordsFailingExitAndRecovery(t *testing.T) {
	root := shortRoot(t)
	startHealthFixture(t, root, map[string]any{
		"healthcheck": map[string]any{"test": []string{"CMD-SHELL", `
if [ ! -f allow ]; then printf 'starting'; exit 2; fi
printf 'ready'`}, "interval": 30 * time.Millisecond, "retries": 1},
	})
	path := filepath.Join(testPaths(root).State, "health.json")
	failed := awaitHealth(t, path, func(record healthRecord) bool { return record.Status == healthUnhealthy })
	if failed.FailingStreak == 0 || failed.Log[0].ExitCode != 2 || failed.Log[0].Output != "starting" {
		t.Fatalf("shell failure was not recorded: %+v", failed)
	}
	mustWrite(t, filepath.Join(root, "allow"), "")
	recovered := awaitHealth(t, path, func(record healthRecord) bool { return record.Status == healthHealthy })
	last := recovered.Log[len(recovered.Log)-1]
	if recovered.FailingStreak != 0 || last.ExitCode != 0 || last.Output != "ready" {
		t.Fatalf("shell success did not recover health: %+v", recovered)
	}
}

func startHealthFixture(t *testing.T, root string, spec map[string]any) func() int {
	t.Helper()
	stopFile := filepath.Join(root, "stop-main")
	if err := os.Remove(stopFile); err != nil && !errors.Is(err, os.ErrNotExist) {
		t.Fatal(err)
	}
	spec["version"], spec["cwd"] = formatV2, root
	spec["argv"] = []string{"/bin/sh", "-c", `echo main-output; while [ ! -f stop-main ]; do /bin/sleep 0.02; done; exit 7`}
	writeSpec(t, root, spec)
	paths := testPaths(root)
	done := make(chan int, 1)
	go func() { done <- runInit(paths, hostSystem{}) }()
	stopped, result := false, -1
	stop := func() int {
		if !stopped {
			stopped = true
			if err := os.WriteFile(stopFile, nil, 0o600); err != nil {
				t.Error(err)
			}
			select {
			case result = <-done:
			case <-time.After(5 * time.Second):
				t.Error("fixture did not exit")
			}
		}
		return result
	}
	t.Cleanup(func() { stop() })
	return stop
}

func awaitHealth(t *testing.T, path string, ready func(healthRecord) bool) healthRecord {
	t.Helper()
	var record healthRecord
	waitFor(t, func() bool {
		data, err := readLimited(path, healthRecordLimit)
		if errors.Is(err, os.ErrNotExist) {
			return false
		}
		if err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(data, &record); err != nil {
			t.Fatal(err)
		}
		return ready(record)
	})
	return record
}
