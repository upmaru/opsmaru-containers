package main

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/upmaru/opsmaru-containers/native_init/internal/dns"
)

const drainTimeout = time.Second

// System is the kernel setup init needs. Tests on other systems use no-ops.
type System interface {
	SetHostname(name string) error
	SetSubreaper() error
}

type child struct {
	pid                  int
	exited               bool
	status               syscall.WaitStatus
	killTime             *time.Timer
	manuallyStopped      bool
	cancelRestart        bool
	ownsGroup            bool
	groupSignalAttempted bool
}

func runInit(paths Paths, system System) int {
	return runInitWithDNS(paths, system, func(path string, upstreams []netip.AddrPort) (*dns.Server, error) {
		return dns.Start(dnsListen, path, upstreams)
	})
}

func runInitWithDNS(paths Paths, system System, startDNS func(string, []netip.AddrPort) (*dns.Server, error)) int {
	return runInitWithSetup(paths, system, startDNS, hostMounts{})
}

func runInitWithSetup(paths Paths, system System, startDNS func(string, []netip.AddrPort) (*dns.Server, error), mountSystem mountSystem) int {
	signals := make(chan os.Signal, 16)
	signal.Notify(signals, syscall.SIGCHLD, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP,
		syscall.SIGQUIT, syscall.SIGUSR1, syscall.SIGUSR2, syscall.SIGWINCH)
	defer signal.Stop(signals)

	for _, dir := range []string{paths.State, paths.Logs} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			warn("create %s: %v", dir, err)
			return 128
		}
	}

	spec, specErr := loadSpec(paths.Spec)
	recordVersion := formatV1
	if spec.Version == formatV2 {
		recordVersion = formatV2
	}
	logSpec := LogSpec{Driver: "local", MaxSize: defaultLogSize, MaxFiles: defaultLogKeep}
	if specErr == nil {
		logSpec = spec.Log
	}
	logger, err := openLogger(paths.Logs, logSpec)
	if err != nil {
		warn("open logs: %v", err)
		return 128
	}

	defer func() {
		if err := logger.Close(); err != nil {
			warn("close logs: %v", err)
		}
	}()

	var history *exitHistory
	if specErr == nil && recordVersion == formatV2 {
		history, err = openExitHistory(filepath.Join(paths.State, "exits.log"))
		if err != nil {
			warn("read exit history: %v", err)
			return 128
		}
	}
	lastRun := logger.lastRun
	if previous, err := readRun(paths.Run); err == nil {
		lastRun = max(lastRun, previous.Run)
	} else if !errors.Is(err, os.ErrNotExist) {
		warn("previous run record unreadable: %v", err)
	}
	if history != nil {
		lastRun = max(lastRun, history.lastRun)
	}
	if lastRun == ^uint32(0) {
		warn("run number exhausted")
		return 128
	}
	record := RunRecord{Version: recordVersion, Run: lastRun + 1, StartedAt: timestamp(time.Now())}
	fail := func(failure *startError) int { return writeStartFailure(paths.Run, record, failure) }

	if specErr != nil {
		return fail(&startError{128, specErr.Error()})
	}

	if spec.Hostname != "" {
		if err := system.SetHostname(spec.Hostname); err != nil {
			warn("set hostname: %v", err)
		}
	}
	if err := system.SetSubreaper(); err != nil {
		warn("set child subreaper: %v", err)
	}
	if len(spec.Files) != 0 || len(spec.Mounts) != 0 {
		cleanup, err := prepareMounts(paths, spec, mountSystem)
		if err != nil {
			return fail(&startError{128, fmt.Sprintf("prepare mounts: %v", err)})
		}
		defer cleanup()
	}

	identity, err := resolveIdentity(paths.Root, spec.User, spec.GroupAdd)
	if err != nil {
		return fail(&startError{128, err.Error()})
	}
	if failure := makeCwd(spec.Cwd); failure != nil {
		return fail(failure)
	}
	env := dockerEnv(spec.Hostname, identity.Home, spec.Env)
	path, err := lookPath(spec.Argv[0], env, spec.Cwd)
	if err != nil {
		return fail(startFailure(err))
	}
	credential, err := credentialFor(identity)
	if err != nil {
		return fail(&startError{128, err.Error()})
	}
	if spec.DNS != nil {
		resolver, err := startDNS(filepath.Join(paths.State, "dns.json"), spec.DNS.Upstreams)
		if err != nil {
			return fail(&startError{128, fmt.Sprintf("start DNS: %v", err)})
		}
		defer resolver.Close()
	}

	workload := workload{paths: paths, spec: spec, logger: logger, path: path, env: env, credential: credential}
	return workload.supervise(record, signals, history)
}

func writeStartFailure(path string, record RunRecord, failure *startError) int {
	warn("%s", failure.message)
	record.FinishedAt = ptr(timestamp(time.Now()))
	record.ExitCode = ptr(failure.code)
	record.Error = ptr(failure.message)
	if err := writeRun(path, record); err != nil {
		warn("write run record: %v", err)
	}
	return failure.code
}

// makeCwd creates a missing working directory for the main process, as
// dockerd's SetupWorkingDirectory does before each start: mode 0755, owned by
// the container's root (the shim). A path that exists as something other
// than a directory fails with dockerd's message and its exit code for a
// failed start. An exec's working directory is never created.
func makeCwd(cwd string) *startError {
	if err := os.MkdirAll(cwd, 0o755); err != nil {
		if info, statErr := os.Stat(cwd); statErr == nil && !info.IsDir() {
			return &startError{128, fmt.Sprintf("Cannot mkdir: %s is not a directory", cwd)}
		}
		return &startError{128, err.Error()}
	}
	return nil
}

// cwdError names a working directory the process cannot enter as runc does;
// the error from starting the process names only the program.
func cwdError(cwd string, err error) error {
	if _, statErr := os.Stat(cwd); statErr != nil {
		var pathErr *os.PathError
		if errors.As(statErr, &pathErr) {
			return fmt.Errorf("chdir to cwd (%q) set in config.json failed: %w", cwd, pathErr.Err)
		}
	}
	return err
}

// reap collects every exited descendant; the shim is their subreaper.
func reap(current, auxiliary *child) {
	for {
		target, err := waitTarget(current, syscall.Kill)
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		if err != nil || target == 0 {
			return
		}
		var status syscall.WaitStatus
		pid, err := syscall.Wait4(target, &status, syscall.WNOHANG, nil)
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		if err != nil || pid <= 0 {
			return
		}
		if status.Exited() || status.Signaled() {
			if pid == current.pid {
				current.exited, current.status = true, status
			} else if auxiliary != nil && pid == auxiliary.pid {
				auxiliary.exited, auxiliary.status = true, status
			}
		}
	}
}

func control(current *child, spec Spec, request controlRequest, killNow chan<- struct{}) controlResponse {
	if current.exited {
		return controlResponse{Error: "container is not running"}
	}
	switch request.Op {
	case "kill":
		sig, err := parseSignal(request.Signal)
		if err != nil {
			return controlResponse{Error: err.Error()}
		}
		if err := syscall.Kill(current.pid, sig); err != nil {
			return controlResponse{Error: err.Error()}
		}
		current.manuallyStopped = true
		if killCancelsRestart(spec, sig) {
			current.cancelRestart = true
		}
		return controlResponse{OK: true}
	case "stop":
		name := request.Signal
		if name == "" {
			name = spec.StopSignal
		}
		sig, err := parseSignal(name)
		if err != nil {
			return controlResponse{Error: err.Error()}
		}
		if err := syscall.Kill(current.pid, sig); err != nil {
			if errors.Is(err, syscall.ESRCH) {
				current.cancelRestart = true
			}
			return controlResponse{Error: err.Error()}
		}
		current.cancelRestart = true
		timeout := 10
		if request.Timeout != nil {
			timeout = *request.Timeout
		}
		if timeout >= 0 {
			if current.killTime != nil {
				current.killTime.Stop()
			}
			current.killTime = time.AfterFunc(time.Duration(timeout)*time.Second, func() {
				select {
				case killNow <- struct{}{}:
				default:
				}
			})
		}
		return controlResponse{OK: true}
	case "network-activate":
		if err := activateNetwork(request); err != nil {
			return controlResponse{Error: err.Error()}
		}
		return controlResponse{OK: true}
	default:
		return controlResponse{Error: fmt.Sprintf("unknown operation %q", request.Op)}
	}
}

func exitCode(status syscall.WaitStatus) (int, syscall.Signal) {
	if status.Signaled() {
		return 128 + int(status.Signal()), status.Signal()
	}
	return status.ExitStatus(), 0
}

// credentialFor drops to the process identity. Only root can change it, so a
// non-root shim (in tests) may run the child only as itself.
func credentialFor(identity Identity) (*syscall.Credential, error) {
	if os.Geteuid() == 0 {
		return &syscall.Credential{Uid: identity.UID, Gid: identity.GID, Groups: identity.Groups}, nil
	}
	if identity.UID == uint32(os.Geteuid()) && identity.GID == uint32(os.Getegid()) && len(identity.Groups) == 0 {
		return nil, nil
	}
	return nil, errors.New("changing the user requires root")
}
