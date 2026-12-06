//go:build linux && (amd64 || arm64)

package main

import (
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

const peerTestMode = "OPSMARU_NATIVE_TEST_ROOT_PEER"

func TestNetworkAuthorizedPeer(t *testing.T) {
	if os.Geteuid() != 0 || !testHasCapability(t, capNetAdmin) {
		t.Skip("requires root with effective CAP_NET_ADMIN")
	}
	if err := authorizeTestUnixPeer(t); err != nil {
		t.Fatal(err)
	}
}

func TestNetworkNonrootPeer(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("requires a non-root test user")
	}
	if err := authorizeTestUnixPeer(t); !errors.Is(err, errNetworkPeer) {
		t.Fatalf("non-root Unix peer returned %v", err)
	}
}

func TestNetworkRootWithoutAdmin(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("requires a root test user")
	}
	mode := os.Getenv(peerTestMode)
	if mode == "verify" || !testHasCapability(t, capNetAdmin) {
		if testHasCapability(t, capNetAdmin) {
			t.Fatal("subprocess retained CAP_NET_ADMIN")
		}
		if err := authorizeTestUnixPeer(t); !errors.Is(err, errNetworkPeer) {
			t.Fatalf("root peer without CAP_NET_ADMIN returned %v", err)
		}
		return
	}

	path, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	args := []string{path, "-test.run=^TestNetworkRootWithoutAdmin$", "-test.v"}
	if mode == "drop" {
		runtime.LockOSThread()
		const prCapBSetDrop = 24
		if _, _, err := syscall.RawSyscall6(syscall.SYS_PRCTL, prCapBSetDrop, capNetAdmin, 0, 0, 0, 0); err != 0 {
			t.Fatal(err)
		}
		if err := os.Setenv(peerTestMode, "verify"); err != nil {
			t.Fatal(err)
		}
		t.Fatal(syscall.Exec(path, args, os.Environ()))
	}
	const capSetPCap = 8
	if !testHasCapability(t, capSetPCap) {
		t.Skip("requires CAP_SETPCAP to remove CAP_NET_ADMIN before exec")
	}
	cmd := exec.Command(path, args[1:]...)
	cmd.Env = append(os.Environ(), peerTestMode+"=drop")
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("dropped-capability Unix peer: %v\n%s", err, output)
	}
}

func authorizeTestUnixPeer(t *testing.T) error {
	t.Helper()
	address := &net.UnixAddr{Name: filepath.Join(t.TempDir(), "control.sock"), Net: "unix"}
	listener, err := net.ListenUnix("unix", address)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.DialUnix("unix", nil, address)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	peer, err := listener.AcceptUnix()
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	return authorizeNetworkPeer(peer)
}

func testHasCapability(t *testing.T, bit uint) bool {
	t.Helper()
	contents, err := os.ReadFile("/proc/self/status")
	if err != nil {
		t.Fatal(err)
	}
	for line := range strings.SplitSeq(string(contents), "\n") {
		if value, found := strings.CutPrefix(line, "CapEff:"); found {
			effective, err := strconv.ParseUint(strings.TrimSpace(value), 16, 64)
			if err != nil {
				t.Fatal(err)
			}
			return effective&(1<<bit) != 0
		}
	}
	t.Fatal("missing CapEff in /proc/self/status")
	return false
}
