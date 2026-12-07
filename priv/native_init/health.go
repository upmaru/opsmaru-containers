package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"syscall"
	"time"
)

const (
	healthStarting     = "starting"
	healthHealthy      = "healthy"
	healthUnhealthy    = "unhealthy"
	healthHistoryLimit = 5
	healthOutputLimit  = 4096
	healthRecordLimit  = 128 << 10
	healthOutputDrain  = 100 * time.Millisecond
)

// HealthSpec is the resolved V2 probe configuration. Durations on the wire
// are in nanoseconds, using Docker's defaults for omitted or zero values.
type HealthSpec struct {
	Argv          []string
	Interval      time.Duration
	Timeout       time.Duration
	Retries       int
	StartPeriod   time.Duration
	StartInterval time.Duration
}

func parseHealthSpec(data []byte) (*HealthSpec, error) {
	var wire struct {
		Test          []*string       `json:"test"`
		Interval      json.RawMessage `json:"interval"`
		Timeout       json.RawMessage `json:"timeout"`
		Retries       json.RawMessage `json:"retries"`
		StartPeriod   json.RawMessage `json:"start_period"`
		StartInterval json.RawMessage `json:"start_interval"`
	}
	if err := decodeStrict(data, &wire); err != nil {
		return nil, err
	}
	if len(wire.Test) == 0 || wire.Test[0] == nil {
		return nil, errors.New("test must specify NONE, CMD, or CMD-SHELL")
	}
	spec := &HealthSpec{}
	for _, duration := range []struct {
		name         string
		wire         json.RawMessage
		value        *time.Duration
		defaultValue time.Duration
	}{
		{"interval", wire.Interval, &spec.Interval, 30 * time.Second},
		{"timeout", wire.Timeout, &spec.Timeout, 30 * time.Second},
		{"start_period", wire.StartPeriod, &spec.StartPeriod, 0},
		{"start_interval", wire.StartInterval, &spec.StartInterval, 5 * time.Second},
	} {
		if err := decodeHealthNumber(duration.wire, duration.value); err != nil {
			return nil, fmt.Errorf("%s: %w", duration.name, err)
		}
		if *duration.value == 0 {
			*duration.value = duration.defaultValue
		} else if *duration.value < time.Millisecond {
			return nil, fmt.Errorf("%s must be at least 1ms", duration.name)
		}
	}
	if err := decodeHealthNumber(wire.Retries, &spec.Retries); err != nil {
		return nil, fmt.Errorf("retries: %w", err)
	}
	if spec.Retries < 0 {
		return nil, errors.New("retries must be nonnegative")
	}
	if spec.Retries == 0 {
		spec.Retries = 3
	}
	mode := *wire.Test[0]
	switch mode {
	case "NONE":
		if len(wire.Test) != 1 {
			return nil, errors.New("test NONE does not take a command")
		}
		return nil, nil
	case "CMD":
	case "CMD-SHELL":
		spec.Argv = []string{"/bin/sh", "-c"}
	default:
		return nil, errors.New("test must specify NONE, CMD, or CMD-SHELL")
	}
	if len(wire.Test) < 2 {
		return nil, fmt.Errorf("test %s requires a command", mode)
	}
	for _, arg := range wire.Test[1:] {
		if arg == nil || strings.ContainsRune(*arg, 0) {
			return nil, errors.New("test arguments must be strings without NUL bytes")
		}
		spec.Argv = append(spec.Argv, *arg)
	}
	if spec.Argv[0] == "" {
		return nil, errors.New("test CMD requires a command")
	}
	return spec, nil
}

func decodeHealthNumber(raw json.RawMessage, value any) error {
	if raw == nil {
		return nil
	}
	if string(raw) == "null" {
		return errors.New("must be an integer")
	}
	return json.Unmarshal(raw, value)
}

type healthRecord struct {
	Version       int            `json:"version"`
	Run           uint32         `json:"run"`
	Status        string         `json:"status"`
	FailingStreak int            `json:"failing_streak"`
	Log           []healthResult `json:"log"`
}

type healthResult struct {
	Start    time.Time `json:"start"`
	End      time.Time `json:"end"`
	ExitCode int       `json:"exit_code"`
	Output   string    `json:"output"`
}

func (r *healthRecord) add(spec HealthSpec, runStarted time.Time, result healthResult) {
	if result.ExitCode == 0 {
		r.Status = healthHealthy
		r.FailingStreak = 0
	} else if r.Status != healthStarting || result.Start.Sub(runStarted) >= spec.StartPeriod {
		r.FailingStreak++
		if r.FailingStreak >= spec.Retries {
			r.Status = healthUnhealthy
		}
	}
	result.Start, result.End = result.Start.UTC(), result.End.UTC()
	if len(r.Log) == healthHistoryLimit {
		copy(r.Log, r.Log[1:])
		r.Log[len(r.Log)-1] = result
	} else {
		r.Log = append(r.Log, result)
	}
}

func (r *healthRecord) delay(spec HealthSpec, elapsed time.Duration) time.Duration {
	if r.Status == healthStarting && elapsed < spec.StartPeriod {
		return min(spec.StartInterval, spec.StartPeriod-elapsed)
	}
	return spec.Interval
}

// Only the shim's event loop owns the monitor, its timer and the probe child.
// The output collector drains pipes and never waits for a child process.
type healthMonitor struct {
	spec       HealthSpec
	path       string
	record     healthRecord
	started    time.Time
	cwd        string
	env        []string
	credential *syscall.Credential
	timer      *time.Timer
	probe      *healthProbe
}

func startHealth(spec HealthSpec, path string, run uint32, started time.Time, cwd string,
	env []string, credential *syscall.Credential,
) *healthMonitor {
	m := &healthMonitor{spec: spec, path: path, started: started, cwd: cwd, env: env, credential: credential,
		record: healthRecord{Version: formatV2, Run: run, Status: healthStarting, Log: make([]healthResult, 0, healthHistoryLimit)}}
	m.writeRecord()
	m.schedule()
	return m
}

func (m *healthMonitor) writeRecord() {
	data, err := json.Marshal(m.record)
	if err == nil && len(data)+1 > healthRecordLimit {
		err = fmt.Errorf("health record exceeds %d bytes", healthRecordLimit)
	}
	if err == nil {
		err = writeAtomic(m.path, append(data, '\n'))
	}
	if err != nil {
		warn("write health record: %v", err)
	}
}

func (m *healthMonitor) schedule() {
	if m.timer != nil {
		m.timer.Stop()
	}
	m.timer = time.NewTimer(m.record.delay(m.spec, time.Since(m.started)))
}

func (m *healthMonitor) events() <-chan time.Time {
	if m == nil || m.timer == nil {
		return nil
	}
	return m.timer.C
}

func (m *healthMonitor) activeProbe() *healthProbe {
	if m == nil {
		return nil
	}
	return m.probe
}

func (m *healthMonitor) tick() {
	m.timer = nil
	if m.probe != nil {
		m.probe.timedOut = true
		m.probe.kill()
		return
	}
	started := time.Now()
	probe, err := m.launch(started)
	if err != nil {
		message := limitHealthText(err.Error())
		m.complete(healthResult{Start: started, End: time.Now(), ExitCode: -1, Output: message})
		return
	}
	m.probe = probe
	m.timer = time.NewTimer(m.spec.Timeout)
}

func (m *healthMonitor) collect() {
	probe := m.activeProbe()
	if probe == nil || !probe.child.exited {
		return
	}
	output := probe.output()
	code, _ := exitCode(probe.child.status)
	if probe.timedOut {
		code = -1
		message := fmt.Sprintf("Health check exceeded timeout (%v)", m.spec.Timeout)
		if output != "" {
			message += ": " + output
		}
		output = message
	}
	_ = probe.process.Release()
	m.probe = nil
	m.complete(healthResult{Start: probe.started, End: time.Now(), ExitCode: code, Output: output})
}

func (m *healthMonitor) complete(result healthResult) {
	m.record.add(m.spec, m.started, result)
	m.writeRecord()
	m.schedule()
}

func (m *healthMonitor) close(signals <-chan os.Signal, receive func(os.Signal)) {
	if m == nil {
		return
	}
	if m.timer != nil {
		m.timer.Stop()
	}
	probe := m.probe
	if probe == nil {
		return
	}
	if !probe.child.exited {
		probe.kill()
	}
	_ = probe.output()
	defer probe.process.Release()
	deadline := time.NewTimer(drainTimeout)
	defer deadline.Stop()
	for {
		reap(&probe.child, nil)
		if probe.child.exited {
			return
		}
		select {
		case received := <-signals:
			receive(received)
		case <-deadline.C:
			warn("health check process did not exit during shutdown")
			return
		}
	}
}

type healthProbe struct {
	process  *os.Process
	child    child
	started  time.Time
	timedOut bool
	reader   *os.File
	captured <-chan string
}

func (m *healthMonitor) launch(started time.Time) (*healthProbe, error) {
	path, err := lookPath(m.spec.Argv[0], m.env, m.cwd)
	if err != nil {
		return nil, err
	}
	stdin, err := os.Open(os.DevNull)
	if err != nil {
		return nil, err
	}
	defer stdin.Close()
	reader, writer, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	defer writer.Close()
	process, err := os.StartProcess(path, m.spec.Argv, &os.ProcAttr{
		Dir:   m.cwd,
		Env:   m.env,
		Files: []*os.File{stdin, writer, writer},
		Sys:   &syscall.SysProcAttr{Credential: m.credential, Setpgid: true},
	})
	if err != nil {
		reader.Close()
		return nil, cwdError(m.cwd, err)
	}
	return &healthProbe{process: process, child: child{pid: process.Pid}, started: started,
		reader: reader, captured: captureHealthOutput(reader)}, nil
}

func (p *healthProbe) kill() {
	// Signal the process group only while its directly-owned leader is still
	// unreaped, so the kernel cannot reuse the leader's PID as a group ID.
	if err := syscall.Kill(-p.child.pid, syscall.SIGKILL); err != nil && !errors.Is(err, syscall.ESRCH) {
		warn("kill health check process group: %v", err)
	}
	if err := p.process.Kill(); err != nil && !errors.Is(err, os.ErrProcessDone) {
		warn("kill health check process: %v", err)
	}
}

func (p *healthProbe) output() string {
	// A descendant may still have the pipe open after the leader has exited.
	defer p.reader.Close()
	if err := p.reader.SetReadDeadline(time.Now().Add(healthOutputDrain)); err != nil {
		p.reader.Close()
	}
	return <-p.captured
}

func captureHealthOutput(reader *os.File) <-chan string {
	collector := make(chan string, 1)
	go func() {
		var output healthOutput
		_, _ = io.Copy(&output, reader)
		collector <- output.String()
	}()
	return collector
}

type healthOutput struct {
	data      []byte
	truncated bool
}

func (o *healthOutput) Write(data []byte) (int, error) {
	keep := min(len(data), healthOutputLimit-len(o.data))
	o.data = append(o.data, data[:keep]...)
	o.truncated = o.truncated || keep < len(data)
	return len(data), nil
}

func (o *healthOutput) String() string {
	if o.truncated {
		return string(o.data) + "..."
	}
	return string(o.data)
}

func limitHealthText(text string) string {
	if len(text) > healthOutputLimit {
		return text[:healthOutputLimit] + "..."
	}
	return text
}
