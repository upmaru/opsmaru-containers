package main

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

type workload struct {
	paths      Paths
	spec       Spec
	logger     *Logger
	path       string
	env        []string
	credential *syscall.Credential
}

type workloadRun struct {
	child
	process       *os.Process
	attach        *attachHub
	started       time.Time
	healthStarted time.Time
	health        *healthMonitor
	copiers       [2]*copier
	oomBefore     uint64
	oomKnown      bool
}

func (work workload) supervise(record RunRecord, signals <-chan os.Signal, history *exitHistory) int {
	manager := restartManager{policy: work.spec.Restart}
	calls := make(chan controlCall)
	useAttach := work.spec.TTY || work.spec.OpenStdin
	var await bool
	var control net.Listener
	openControl := func() {
		if listener, err := serveControl(work.paths.Control, calls); err != nil {
			warn("control socket: %v", err)
		} else {
			control = listener
		}
	}
	defer func() {
		if control != nil {
			_ = control.Close()
			_ = os.Remove(work.paths.Control)
		}
	}()
	if useAttach {
		var err error
		await, err = takeAttachDirective(work.paths)
		if err != nil {
			return writeStartFailure(work.paths.Run, record, &startError{128, err.Error()})
		}
		await = await && work.spec.OpenStdin
		openControl()
	}
	for {
		record = RunRecord{
			Version: record.Version, Run: record.Run, RestartCount: manager.count, StartedAt: timestamp(time.Now()),
		}
		if manager.count != 0 {
			if failure := makeCwd(work.spec.Cwd); failure != nil {
				return writeStartFailure(work.paths.Run, record, failure)
			}
			path, err := lookPath(work.spec.Argv[0], work.env, work.spec.Cwd)
			if err != nil {
				return writeStartFailure(work.paths.Run, record, startFailure(err))
			}
			work.path = path
		}
		current, timeout, cancelled, failure := work.launch(record.Run, useAttach, await, signals, calls)
		await = false
		record.AttachTimeout = timeout
		if cancelled != 0 {
			return work.cancelBeforeLaunch(record, cancelled, history)
		}
		if failure != nil {
			return writeStartFailure(work.paths.Run, record, failure)
		}
		record.Pid, record.StartedAt = current.pid, timestamp(current.started)
		if !work.writeRun(record) {
			current.cancelRestart = true
		}
		work.startHealth(current, record.Run)
		if manager.count == 0 && !useAttach {
			openControl()
		}

		finished := current.wait(work.spec, signals, calls)
		work.finish(current, &record, finished, signals)
		delay := work.restartDelay(&manager, current, record, finished, history)
		record.Restarting, record.RestartCount = delay != 0, manager.count
		written := work.writeRun(record)
		current.attach.close(time.Now().Add(drainTimeout))
		if !written || !record.Restarting {
			return *record.ExitCode
		}
		if !waitForRestart(work.spec, delay, signals, calls, current) {
			record.Restarting = false
			work.writeRun(record)
			return *record.ExitCode
		}
		record.Run++
	}
}

func (work workload) cancelBeforeLaunch(record RunRecord, stop syscall.Signal, history *exitHistory) int {
	record.FinishedAt = ptr(timestamp(time.Now()))
	record.Signal = ptr(signalName(stop))
	record.ExitCode = ptr(128 + int(stop))
	if history != nil {
		if err := history.append(record); err != nil {
			warn("append cancelled run: %v", err)
		}
	}
	work.writeRun(record)
	return *record.ExitCode
}

func (work workload) launch(run uint32, useAttach, await bool, signals <-chan os.Signal, calls <-chan controlCall) (*workloadRun, bool, syscall.Signal, *startError) {
	streams, err := openWorkloadIO(work.spec)
	if err != nil {
		return nil, false, 0, &startError{128, err.Error()}
	}
	defer streams.closeChild()

	var attach *attachHub
	var timedOut bool
	if useAttach {
		attach, err = openAttach(work.paths, run, work.spec, streams.input, streams.terminal)
		if err != nil {
			streams.closeParent()
			return nil, false, 0, &startError{128, err.Error()}
		}
		if await {
			var stop syscall.Signal
			timedOut, stop = waitForAttach(attach, work.spec, attachWait, signals, calls)
			if stop != 0 {
				streams.closeParent()
				attach.close(time.Now())
				return nil, false, stop, nil
			}
		}
	}

	oomBefore, oomKnown := readOOMKills(work.paths.CgroupEvents)
	started := time.Now()
	process, err := os.StartProcess(work.path, work.spec.Argv, &os.ProcAttr{
		Dir:   work.spec.Cwd,
		Env:   work.env,
		Files: streams.child[:],
		Sys:   streams.processAttributes(work.credential, work.spec.Restart.enabled()),
	})
	// The probe grace period begins after the workload has exec'd.
	healthStarted := time.Now()
	if err != nil {
		streams.closeParent()
		attach.close(time.Now())
		return nil, timedOut, 0, startFailure(cwdError(work.spec.Cwd, err))
	}

	current := &workloadRun{
		child:   child{pid: process.Pid, ownsGroup: work.spec.Restart.enabled()},
		process: process, attach: attach, started: started, healthStarted: healthStarted,
		oomBefore: oomBefore, oomKnown: oomKnown,
		copiers: streams.copiers(run, work.logger, attach),
	}
	return current, timedOut, 0, nil
}

// Publish run.json before generating the new health file. Readers can then
// reject the old health file until the new monitor replaces it.
func (work workload) startHealth(current *workloadRun, run uint32) {
	if work.spec.Healthcheck != nil {
		current.health = startHealth(*work.spec.Healthcheck, filepath.Join(work.paths.State, "health.json"), run,
			current.healthStarted, work.spec.Cwd, work.env, work.credential)
	}
}

func (current *workloadRun) wait(spec Spec, signals <-chan os.Signal, calls <-chan controlCall) time.Time {
	killNow := make(chan struct{}, 1)
	reapChildren := func() {
		var auxiliary *child
		if probe := current.health.activeProbe(); probe != nil {
			auxiliary = &probe.child
		}
		reap(&current.child, auxiliary)
		if !current.exited {
			current.health.collect()
		}
	}
	reapChildren()
	for !current.exited {
		select {
		case received := <-signals:
			switch received {
			case syscall.SIGCHLD:
				reapChildren()
			case syscall.SIGTERM:
				current.cancelRestart = true
				stopSignal, _ := parseSignal(spec.StopSignal)
				_ = syscall.Kill(current.pid, stopSignal)
			default:
				_ = syscall.Kill(current.pid, received.(syscall.Signal))
			}
		case call := <-calls:
			call.reply <- control(&current.child, spec, call.request, killNow)
		case <-killNow:
			_ = syscall.Kill(current.pid, syscall.SIGKILL)
		case <-current.health.events():
			probe := current.health.activeProbe()
			reapChildren()
			if !current.exited && probe == current.health.activeProbe() {
				current.health.tick()
			}
		}
	}
	if current.killTime != nil {
		current.killTime.Stop()
	}
	return time.Now()
}

func (work workload) finish(current *workloadRun, record *RunRecord, finished time.Time, signals <-chan os.Signal) {
	current.health.close(signals, func(received os.Signal) {
		if received == syscall.SIGTERM {
			current.cancelRestart = true
		}
	})

	if work.spec.Restart.enabled() && !current.waitForGroupExit() {
		warn("the previous workload process group did not exit; suppressing restart")
		current.cancelRestart = true
	}
	_ = current.process.Release()

	deadline := time.Now().Add(drainTimeout)
	for _, copier := range current.copiers {
		copier.drain(deadline)
	}
	if err := work.logger.Flush(); err != nil {
		warn("sync logs: %v", err)
		current.cancelRestart = true
	}

	code, signalled := exitCode(current.status)
	record.FinishedAt = ptr(timestamp(finished))
	record.ExitCode = ptr(code)
	if signalled != 0 {
		record.Signal = ptr(signalName(signalled))
	}
	if oomAfter, ok := readOOMKills(work.paths.CgroupEvents); ok && current.oomKnown && oomAfter > current.oomBefore {
		record.OOMKilled = true
	}
}

func (current *workloadRun) waitForGroupExit() bool {
	if !current.groupSignalAttempted {
		return false
	}
	// After reaping the leader we cannot assume that a numeric group is
	// still ours. Signal 0 only observes existence, and a recycled group
	// can at worst conservatively suppress a restart.
	group := -current.pid
	deadline := time.Now().Add(drainTimeout)
	for {
		reap(&current.child, nil)
		err := syscall.Kill(group, 0)
		if errors.Is(err, syscall.ESRCH) {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func (work workload) restartDelay(manager *restartManager, current *workloadRun, record RunRecord, finished time.Time, history *exitHistory) time.Duration {
	if history != nil {
		if err := history.append(record); err != nil {
			warn("append exit history: %v", err)
			return 0
		}
	}
	if record.Run == ^uint32(0) {
		return 0
	}
	return manager.next(*record.ExitCode, finished.Sub(current.started), current.cancelRestart, current.manuallyStopped)
}

func (work workload) writeRun(record RunRecord) bool {
	if err := writeRun(work.paths.Run, record); err != nil {
		warn("write run record: %v", err)
		return false
	}
	return true
}

func waitForRestart(spec Spec, delay time.Duration, signals <-chan os.Signal, calls <-chan controlCall, previous *workloadRun) bool {
	timer := time.NewTimer(delay)
	defer timer.Stop()
	for {
		select {
		case received := <-signals:
			if received == syscall.SIGTERM {
				return false
			}
			if received == syscall.SIGCHLD {
				reap(&previous.child, nil)
			}
		case call := <-calls:
			if cancelBackoff(spec, call) {
				return false
			}
		case <-timer.C:
			return allowRestart(spec, signals, calls, previous)
		}
	}
}

// Handle already waiting stops before opening the next run.
func allowRestart(spec Spec, signals <-chan os.Signal, calls <-chan controlCall, previous *workloadRun) bool {
	for {
		select {
		case received := <-signals:
			if received == syscall.SIGTERM {
				return false
			}
			if received == syscall.SIGCHLD {
				reap(&previous.child, nil)
			}
		case call := <-calls:
			if cancelBackoff(spec, call) {
				return false
			}
		default:
			return true
		}
	}
}

func cancelBackoff(spec Spec, call controlCall) bool {
	return cancelPendingStart(spec, call, "container is waiting to restart")
}

func cancelPendingStart(spec Spec, call controlCall, reason string) bool {
	name := call.request.Signal
	if call.request.Op == "stop" && name == "" {
		name = spec.StopSignal
	}
	sig, err := parseSignal(name)
	if call.request.Op == "stop" || call.request.Op == "kill" {
		if err != nil {
			call.reply <- controlResponse{Error: err.Error()}
			return false
		}
		if call.request.Op == "stop" || killCancelsRestart(spec, sig) {
			call.reply <- controlResponse{OK: true}
			return true
		}
	}
	call.reply <- controlResponse{Error: reason}
	return false
}

func killCancelsRestart(spec Spec, signal syscall.Signal) bool {
	stop, _ := parseSignal(spec.StopSignal)
	return signal == syscall.SIGKILL || signal == stop
}
