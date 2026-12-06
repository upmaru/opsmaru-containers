//go:build linux && (amd64 || arm64)

package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"syscall"
	"unsafe"
)

// Linux UAPI constants absent from Go's syscall package on our Linux targets.
const (
	soPeerPIDFD        = 77
	sysPIDFDSendSignal = 424
	capabilityVersion3 = 0x20080522
	capNetAdmin        = 12
)

var errNetworkPeer = errors.New("network activation requires guest root with effective CAP_NET_ADMIN in init's user namespace")

func authorizeNetworkPeer(connection net.Conn) error {
	unixConnection, ok := connection.(*net.UnixConn)
	if !ok {
		return errNetworkPeer
	}
	raw, err := unixConnection.SyscallConn()
	if err != nil {
		return err
	}

	var peerErr error
	err = raw.Control(func(fd uintptr) {
		peerErr = checkNetworkPeer(int(fd))
	})
	if err != nil {
		return err
	}
	return peerErr
}

func checkNetworkPeer(fd int) error {
	peer, err := syscall.GetsockoptUcred(fd, syscall.SOL_SOCKET, syscall.SO_PEERCRED)
	if err != nil || peer.Pid <= 0 || peer.Uid != 0 {
		return errNetworkPeer
	}
	pidfd, err := syscall.GetsockoptInt(fd, syscall.SOL_SOCKET, soPeerPIDFD)
	if err != nil {
		return fmt.Errorf("verify network activation peer: %w", err)
	}
	defer syscall.Close(pidfd)

	header := struct {
		version uint32
		pid     int32
	}{version: capabilityVersion3, pid: peer.Pid}
	var caps [2]struct {
		effective, permitted, inheritable uint32
	}
	_, _, errno := syscall.RawSyscall(syscall.SYS_CAPGET, uintptr(unsafe.Pointer(&header)), uintptr(unsafe.Pointer(&caps[0])), 0)
	if errno != 0 || caps[0].effective&(1<<capNetAdmin) == 0 {
		return errNetworkPeer
	}
	own, err := os.Stat("/proc/self/ns/user")
	if err != nil {
		return fmt.Errorf("read init user namespace: %w", err)
	}
	other, err := os.Stat(fmt.Sprintf("/proc/%d/ns/user", peer.Pid))
	if err != nil || !os.SameFile(own, other) {
		return errNetworkPeer
	}
	// The numeric PID above is valid only while the socket's original peer
	// still exists. Signal zero checks the stable pidfd without sending a signal.
	_, _, errno = syscall.Syscall6(sysPIDFDSendSignal, uintptr(pidfd), 0, 0, 0, 0, 0)
	if errno != 0 {
		return fmt.Errorf("verify network activation peer is still present: %w", errno)
	}
	return nil
}
