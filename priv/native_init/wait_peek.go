package main

import (
	"errors"
	"syscall"
	"unsafe"
)

// peekExitedChild returns the next waitable child without reaping it. The
// shim is its only waiter, so the PID cannot be recycled before Wait4.
func peekExitedChild() (int, error) {
	// The first three siginfo_t fields precede the platform's PID slot.
	var info [16]uint64
	const waitAll = 0 // P_ALL on Linux and Darwin.
	_, _, errno := syscall.Syscall6(syscall.SYS_WAITID, waitAll, 0, uintptr(unsafe.Pointer(&info)),
		syscall.WEXITED|syscall.WNOHANG|syscall.WNOWAIT, 0, 0)
	if errno != 0 {
		return 0, errno
	}
	fields := (*[32]int32)(unsafe.Pointer(&info))
	pid := fields[waitPIDField]
	if pid != 0 && (pid < 0 || fields[0] != int32(syscall.SIGCHLD)) {
		return 0, errors.New("invalid child exit notification")
	}
	return int(pid), nil
}

func waitTarget(current *child, signalGroup func(int, syscall.Signal) error) (int, error) {
	if !current.ownsGroup || current.exited {
		return -1, nil
	}
	pid, err := peekExitedChild()
	if err != nil {
		if errors.Is(err, syscall.EINTR) || errors.Is(err, syscall.ECHILD) {
			return 0, err
		}
		// We can still reap the workload, but its group is no longer safe
		// to signal. Keep its original exit and suppress the next start.
		warn("observe process group leader before reaping: %v", err)
		current.ownsGroup = false
		return -1, nil
	}
	if pid == current.pid && pid > 0 {
		err := signalGroup(-pid, syscall.SIGKILL)
		// Darwin can report EPERM for a group containing only its zombie
		// leader. After collecting the leader, require absence in all cases.
		current.groupSignalAttempted = err == nil || errors.Is(err, syscall.ESRCH) || errors.Is(err, syscall.EPERM)
	}
	return pid, nil
}
