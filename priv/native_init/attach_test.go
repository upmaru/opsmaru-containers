package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestAttachSpecV2(t *testing.T) {
	for _, field := range []string{"tty", "open_stdin", "stdin_once"} {
		for _, value := range []string{"false", "true", "null", "1", "\"true\""} {
			for _, version := range []int{1, 2} {
				wire := fmt.Sprintf("{\"version\":%d,\"argv\":[\"x\"],%q:%s}", version, field, value)
				want := version == 2 && (value == "false" || value == "true")
				if _, err := parseSpec([]byte(wire)); (err == nil) != want {
					t.Errorf("parse %s: %v", wire, err)
				}
			}
		}
	}
}

func TestAttachPipesAcceptEarlyInputAndDrainImmediateExit(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	spec := map[string]any{
		"version": formatV2, "open_stdin": true, "stdin_once": true, "cwd": root,
		"argv": []string{"/bin/sh", "-c", "touch launched; printf FIRST; printf ERROR >&2; cat; printf AFTER_EOF; exit 17"},
	}
	writeSpec(t, root, spec)
	writeAttachFixtureDirective(t, paths, "{\"await_attach\":true}")
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	awaitAttachFile(t, attachPath(paths))
	if _, err := os.Stat(filepath.Join(root, "launched")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("workload ran ahead of pre-start attach: %v", err)
	}
	helper := attachFixtureCommand(t, root, "attach-stdin")
	helper.Env = append(helper.Env, "NATIVE_INIT_TEST_ATTACH_RUN=1")
	var stdout, stderr bytes.Buffer
	helper.Stdin, helper.Stdout, helper.Stderr = strings.NewReader("pre-start\n"), &stdout, &stderr
	if err := helper.Run(); err != nil {
		t.Fatalf("relay: %v stdout=%s stderr=%s", err, stdout.String(), stderr.String())
	}
	if stdout.String() != "FIRSTpre-start\nAFTER_EOF" || stderr.String() != "ERROR" {
		t.Fatalf("stdout=%q stderr=%q", stdout.String(), stderr.String())
	}
	waitAttachCommand(t, cmd, 17)
	record, err := readRun(paths.Run)
	if err != nil || record.AttachTimeout || record.ExitCode == nil || *record.ExitCode != 17 {
		t.Fatalf("record=%+v err=%v", record, err)
	}
	if _, err := os.Lstat(filepath.Join(paths.State, "start.json")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("startup directive not consumed: %v", err)
	}
	if _, err := os.Lstat(attachPath(paths)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("attach socket leaked: %v", err)
	}
	if out, errOut, _ := output(t, root); out != stdout.String() || errOut != stderr.String() {
		t.Fatalf("logs stdout=%q stderr=%q", out, errOut)
	}
}

func TestAttachTTYSizeResizeAndEOFKeepOneLogStream(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{
		"version": formatV2, "tty": true, "open_stdin": true, "stdin_once": true,
		"argv": []string{"/bin/sh", "-c", "printf 'FIRST\\n' >&2; /bin/stty size; steps=0; while [ $steps -lt 100 ] && [ \"$(/bin/stty size)\" != '30 90' ]; do steps=$((steps + 1)); sleep 0.02; done; /bin/stty size; read -r word; echo reply:$word; read -r word || echo EOF; exit 17"},
	})
	writeAttachFixtureDirective(t, paths, "{\"await_attach\":true}")

	// Start the exec helper ahead of the socket. It must connect without the
	// host issuing a second Incus exec. A PTY plays the role of Incus exec.
	master, slave, err := openPTY()
	if err != nil {
		t.Fatal(err)
	}
	defer master.Close()
	defer slave.Close()
	if err := onTerminal(master, (terminalSize{rows: 40, cols: 100}).apply); err != nil {
		t.Fatal(err)
	}
	helper := attachFixtureCommand(t, root, "attach-stdin")
	helper.Stdin, helper.Stdout, helper.Stderr = slave, slave, slave
	helper.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	if err := helper.Start(); err != nil {
		t.Fatal(err)
	}
	slave.Close()
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}

	if err := master.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(master)
	assertTerminalLine(t, reader, "FIRST")
	assertTerminalLine(t, reader, "40 100")
	if err := onTerminal(master, (terminalSize{rows: 30, cols: 90}).apply); err != nil {
		t.Fatal(err)
	}
	// The child reports its independently observed resize before reading input.
	assertTerminalLine(t, reader, "30 90")
	if _, err := master.Write([]byte("hi\n")); err != nil {
		t.Fatal(err)
	}
	assertTerminalLine(t, reader, "hi")
	assertTerminalLine(t, reader, "reply:hi")
	if _, err := master.Write([]byte{4}); err != nil {
		t.Fatal(err)
	}
	// Canonical Darwin TTYs can echo the EOF key with a caret and erase it.
	if eof, err := reader.ReadString('\n'); err != nil || !strings.HasSuffix(eof, "EOF\r\n") {
		t.Fatalf("terminal did not receive EOF: %q, %v", eof, err)
	}
	waitAttachCommand(t, helper, 0)
	waitAttachCommand(t, cmd, 17)
	if out, errOut, _ := output(t, root); !strings.Contains(out, "FIRST\r\n40 100\r\n") || !strings.Contains(out, "30 90\r\n") || !strings.HasSuffix(out, "EOF\r\n") || errOut != "" {
		t.Fatalf("tty logs stdout=%q stderr=%q", out, errOut)
	}
}

func TestAttachTTYStdinOnceDeliversFinalPartialLineAndEOF(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	script := `/bin/stty -echo eof '^E' || exit 80; printf 'READY\n'; /bin/cat; printf '<EOF>\n'; exit 17`
	writeSpec(t, root, map[string]any{
		"version": formatV2, "tty": true, "open_stdin": true, "stdin_once": true,
		"argv": []string{"/bin/sh", "-c", script},
	})
	writeAttachFixtureDirective(t, paths, "{\"await_attach\":true}")
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	helper := attachFixtureCommand(t, root, "attach-stdin")
	stdin, err := helper.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := helper.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := helper.Start(); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(stdout)
	assertTerminalLine(t, reader, "READY")
	if _, err := io.WriteString(stdin, "final partial line"); err != nil {
		t.Fatal(err)
	}
	if err := stdin.Close(); err != nil {
		t.Fatal(err)
	}
	assertTerminalLine(t, reader, "final partial line<EOF>")
	waitAttachCommand(t, helper, 0)
	waitAttachCommand(t, cmd, 17)
}

func TestAttachDetachLeavesWorkloadAndAllowsNewInput(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{
		"version": formatV2, "open_stdin": true, "cwd": root,
		"argv": []string{"/bin/sh", "-c", "read -r a; printf '%s' \"$a\"; touch first; read -r b; printf '%s' \"$b\"; exit 17"},
	})
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	awaitAttachFile(t, attachPath(paths))
	first := dialAttachFixture(t, paths, true)
	if err := writeAttachPacket(first, attachPacket{attachInput, []byte("one\n")}); err != nil {
		t.Fatal(err)
	}
	if text, err := readAttachPacket(first); err != nil || string(text.data) != "one" {
		t.Fatalf("first attach output=%s err=%v", text.data, err)
	}
	first.Close()
	record := awaitAttachRun(t, paths.Run)
	if err := syscall.Kill(record.Pid, 0); err != nil {
		t.Fatalf("workload died on detach: %v", err)
	}
	second := dialAttachFixture(t, paths, true)
	if err := writeAttachPacket(second, attachPacket{attachInput, []byte("two\n")}); err != nil {
		t.Fatal(err)
	}
	if text, err := readAttachPacket(second); err != nil || string(text.data) != "two" {
		t.Fatalf("second attach output=%s err=%v", text.data, err)
	}
	second.Close()
	waitAttachCommand(t, cmd, 17)
}

func TestAttachOutputOnlyDoesNotReleaseInputLatchAndStopCancelsStart(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{
		"version": formatV2, "open_stdin": true, "cwd": root,
		"restart": map[string]any{"name": "always"},
		"argv":    []string{"/bin/sh", "-c", "touch launched; exit 17"},
	})
	writeAttachFixtureDirective(t, paths, "{\"await_attach\":true}")
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	awaitAttachFile(t, attachPath(paths))
	observer := dialAttachFixture(t, paths, false)
	defer observer.Close()
	if err := callControl(paths.Control, controlRequest{Op: "stop"}); err != nil {
		t.Fatal(err)
	}
	waitAttachCommand(t, cmd, 143)
	if _, err := os.Stat(filepath.Join(root, "launched")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("workload ran ahead of input-bearing attach: %v", err)
	}
	record, err := readRun(paths.Run)
	if err != nil || record.Pid != 0 || record.AttachTimeout || record.Restarting || record.ExitCode == nil || *record.ExitCode != 143 {
		t.Fatalf("run=%+v err=%v", record, err)
	}
}

func TestAttachOutputOnlyTTYPreservesTerminalSignalsAndDetaches(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	script := `
count=0
while [ "$count" -lt 120 ] && [ ! -f stop ]; do
	echo alive
	count=$((count+1))
	sleep 0.03
done
exit 17
`
	writeSpec(t, root, map[string]any{
		"version": formatV2, "tty": true, "cwd": root,
		"argv": []string{"/bin/sh", "-c", script},
	})
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	awaitAttachFile(t, attachPath(paths))
	record := awaitAttachRun(t, paths.Run)
	master, slave, err := openPTY()
	if err != nil {
		t.Fatal(err)
	}
	defer master.Close()
	defer slave.Close()
	modes := func() syscall.Termios {
		t.Helper()
		var current syscall.Termios
		if err := onTerminal(master, func(fd uintptr) error {
			var err error
			current, err = readTermios(fd)
			return err
		}); err != nil {
			t.Fatal(err)
		}
		return current
	}
	original := modes()
	if original.Lflag&syscall.ISIG == 0 {
		t.Fatal("fixture terminal signals are disabled")
	}
	helper := attachFixtureCommand(t, root, "attach")
	helper.Stdin, helper.Stdout, helper.Stderr = slave, slave, slave
	helper.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true, Ctty: 0}
	if err := helper.Start(); err != nil {
		t.Fatal(err)
	}
	slave.Close()
	if err := master.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(master)
	if line, err := reader.ReadString('\n'); line != "alive\r\n" || err != nil {
		t.Fatalf("TTY output changed in the relay: %q (%v)", line, err)
	}
	during := modes()
	if during.Iflag != original.Iflag || during.Lflag != original.Lflag ||
		during.Cflag != original.Cflag || during.Cc != original.Cc {
		t.Fatalf("output-only attach changed input or signal settings: before=%+v during=%+v", original, during)
	}

	// Use the foreground terminal's interrupt key. The kernel should
	// signal this output-only helper and leave the separate workload alive.
	if _, err := master.Write([]byte{original.Cc[syscall.VINTR]}); err != nil {
		t.Fatal(err)
	}
	// Drain the PTY before waiting on its session leader. Darwin waits for
	// unread terminal output during exit; Linux can report EIO at EOF.
	if _, err := io.Copy(io.Discard, reader); err != nil && !errors.Is(err, syscall.EIO) {
		t.Fatalf("foreground interrupt did not end the attach relay: %v", err)
	}
	master.Close()
	waitAttachCommand(t, helper, 0)
	if err := syscall.Kill(record.Pid, 0); err != nil {
		t.Fatalf("workload ended when output-only helper detached: %v", err)
	}
	mustWrite(t, filepath.Join(root, "stop"), "")
	waitAttachCommand(t, cmd, 17)
}

func TestAttachClosesAfterOneWorkloadRunAcrossShimRestart(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{
		"version": formatV2, "open_stdin": true, "cwd": root,
		"restart": map[string]any{"name": "on-failure", "maximum_retry_count": 1},
		"argv":    []string{"/bin/sh", "-c", "if [ -f started ]; then echo second; exit 0; fi; touch started; echo first; exit 17"},
	})
	writeAttachFixtureDirective(t, paths, "{\"await_attach\":true}")
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	helper := attachFixtureCommand(t, root, "attach-stdin")
	out, err := helper.Output()
	if err != nil || string(out) != "first\n" {
		t.Fatalf("first helper mixed runs: out=%q err=%v", out, err)
	}
	waitAttachCommand(t, cmd, 0)
	stdout, stderr, runs := output(t, root)
	if stdout != "first\nsecond\n" || stderr != "" || len(runs) != 2 || runs[0] != 1 || runs[1] != 2 {
		t.Fatalf("restart logs stdout=%q stderr=%q runs=%v", stdout, stderr, runs)
	}
}

func TestAttachTimeoutStartsChildAndIsNotReusedOnRestart(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{
		"version": formatV2, "open_stdin": true, "cwd": root,
		"restart": map[string]any{"name": "on-failure", "maximum_retry_count": 1},
		"argv":    []string{"/bin/sh", "-c", "exit 17"},
	})
	writeAttachFixtureDirective(t, paths, "{\"await_attach\":true}")
	began := time.Now()
	cmd := attachFixtureCommand(t, root, "init")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	waitAttachCommand(t, cmd, 17)
	if waited := time.Since(began); waited < attachWait || waited > attachWait+5*time.Second {
		t.Fatalf("timeout must apply once, actual elapsed %s", waited)
	}
	record, err := readRun(paths.Run)
	if err != nil || record.AttachTimeout || record.Run != 2 || record.RestartCount != 1 {
		t.Fatalf("run=%+v err=%v", record, err)
	}
}

func TestAttachRejectsMalformedFramesAndDirectives(t *testing.T) {
	var header [5]byte
	header[0] = streamStdout
	binary.BigEndian.PutUint32(header[1:], recordMax+1)
	if _, err := readAttachPacket(bytes.NewReader(header[:])); err == nil {
		t.Fatal("oversized packet accepted")
	}
	binary.BigEndian.PutUint32(header[1:], 1)
	if err := relayAttachOutput(bytes.NewReader(header[:]), io.Discard, io.Discard); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("truncated packet body treated as a clean close: %v", err)
	}

	paths := testPaths(shortRoot(t))
	for _, wire := range []string{"{}", "{\"await_attach\":null}", "{\"await_attach\":true,\"other\":false}", strings.Repeat(" ", 1025)} {
		writeAttachFixtureDirective(t, paths, wire)
		if _, err := takeAttachDirective(paths); err == nil {
			t.Fatalf("invalid directive accepted: %q", wire)
		}
	}
	directivePath := filepath.Join(paths.State, "start.json")
	targetPath := filepath.Join(paths.State, "other.json")
	if err := os.Rename(directivePath, targetPath); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(targetPath, directivePath); err != nil {
		t.Fatal(err)
	}
	if _, err := takeAttachDirective(paths); err == nil {
		t.Fatal("symlink directive accepted")
	}
	if _, err := os.Stat(targetPath); err != nil {
		t.Fatalf("unsafe directive removed unrelated target: %v", err)
	}
}

func TestAttachRejectsStaleRunBeforeResizingOrOwningInput(t *testing.T) {
	paths := testPaths(shortRoot(t))
	if err := os.MkdirAll(paths.State, 0o700); err != nil {
		t.Fatal(err)
	}
	master, slave, err := openPTY()
	if err != nil {
		t.Fatal(err)
	}
	defer master.Close()
	defer slave.Close()
	size := func() terminalSize {
		t.Helper()
		var actual terminalSize
		if err := onTerminal(master, func(fd uintptr) error {
			var err error
			actual, err = readTerminalSize(fd)
			return err
		}); err != nil {
			t.Fatal(err)
		}
		return actual
	}
	original := terminalSize{rows: 40, cols: 100}
	if err := onTerminal(master, original.apply); err != nil {
		t.Fatal(err)
	}
	hub, err := openAttach(paths, 2, Spec{OpenStdin: true, StdinOnce: true}, master, master)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { hub.close(time.Now().Add(time.Second)) }()

	dial := func() *net.UnixConn {
		t.Helper()
		conn, err := awaitAttachSocket(paths)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		return conn
	}
	requested := terminalSize{rows: 30, cols: 90}
	if err := attachToWorkload(dial(), attachOptions(true, 1, requested)); err == nil {
		t.Fatal("previous-run helper was accepted by the new workload")
	}
	if got := size(); got != original {
		t.Fatalf("stale helper resized the new workload: %+v", got)
	}
	select {
	case <-hub.ready:
		t.Fatal("stale helper released the new run's input latch")
	default:
	}
	if err := attachToWorkload(dial(), attachOptions(true, 2, requested)); err != nil {
		t.Fatalf("current helper could not claim one-time stdin after stale rejection: %v", err)
	}
	if got := size(); got != requested {
		t.Fatalf("current helper did not resize the workload: %+v", got)
	}
	select {
	case <-hub.ready:
	default:
		t.Fatal("current input-bearing helper did not release the latch")
	}
}

func TestAttachSlowObserverCannotBlockOutputOrLaterSessions(t *testing.T) {
	paths := testPaths(shortRoot(t))
	if err := os.MkdirAll(paths.State, 0o700); err != nil {
		t.Fatal(err)
	}
	hub, err := openAttach(paths, 1, Spec{}, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { hub.close(time.Now().Add(time.Second)) }()
	slow := dialAttachFixture(t, paths, false)
	if err := slow.SetReadBuffer(1024); err != nil {
		t.Fatal(err)
	}

	// Complete the input phase of a malformed attach. It must never
	// release the latch, nor poison a later, well-formed session.
	bad, err := awaitAttachSocket(paths)
	if err != nil {
		t.Fatal(err)
	}
	_ = bad.SetDeadline(time.Now().Add(time.Second))
	if err := writeAttachPacket(bad, attachPacket{attachStart, []byte{1}}); err != nil {
		t.Fatal(err)
	}
	if _, err := readAttachPacket(bad); err == nil {
		t.Fatal("malformed hello negotiated a session")
	}
	bad.Close()
	select {
	case <-hub.ready:
		t.Fatal("invalid hello or output-only attach released the input latch")
	default:
	}

	payload := make([]byte, recordMax)
	burst := func() {
		for range 128 * attachQueue {
			hub.publish(streamStdout, payload)
		}
	}
	published := make(chan struct{})
	go func() {
		burst()
		close(published)
	}()
	select {
	case <-published:
	case <-time.After(2 * time.Second):
		t.Fatal("slow observer blocked publication")
	}
	n, err := io.Copy(io.Discard, slow)
	if err != nil || n >= int64(len(payload)*(128*attachQueue)) {
		t.Fatalf("slow observer did not close before full flood: bytes=%d err=%v", n, err)
	}
	next := dialAttachFixture(t, paths, false)
	hub.publish(streamStdout, []byte("still publishing"))
	got, err := readAttachPacket(next)
	if err != nil || got.kind != streamStdout || string(got.data) != "still publishing" {
		t.Fatalf("later observer frame=%+v err=%v", got, err)
	}
}

func TestAttachV1IgnoresStartDirective(t *testing.T) {
	root := shortRoot(t)
	paths := testPaths(root)
	writeSpec(t, root, map[string]any{"argv": []string{"/bin/echo", "legacy"}})
	writeAttachFixtureDirective(t, paths, "invalid legacy file")
	if err := attachFixtureCommand(t, root, "init").Run(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(paths.State, "start.json")); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(attachPath(paths)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("legacy path opened attach socket: %v", err)
	}
}

func attachFixtureCommand(t *testing.T, root, mode string) *exec.Cmd {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 17*time.Second)
	t.Cleanup(cancel)
	cmd := exec.CommandContext(ctx, os.Args[0])
	cmd.Env = append(os.Environ(), "NATIVE_INIT_TEST_ATTACH="+mode, "NATIVE_INIT_TEST_ROOT="+root)
	cmd.WaitDelay = time.Second
	t.Cleanup(func() {
		if cmd.Process != nil && cmd.ProcessState == nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		}
	})
	return cmd
}

func writeAttachFixtureDirective(t *testing.T, paths Paths, directive string) {
	t.Helper()
	if err := os.MkdirAll(paths.State, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(paths.State, "start.json"), []byte(directive), 0o600); err != nil {
		t.Fatal(err)
	}
}

func waitAttachCommand(t *testing.T, cmd *exec.Cmd, expected int) {
	t.Helper()
	err := cmd.Wait()
	if expected == 0 && err == nil {
		return
	}
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != expected {
		t.Fatalf("helper %s expected exit %d, received %v", cmd.Env[len(cmd.Env)-2], expected, err)
	}
}

func awaitAttachFile(t *testing.T, path string) {
	t.Helper()
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
		if _, err := os.Lstat(path); err == nil {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("waiting for %s", path)
}

func awaitAttachRun(t *testing.T, path string) RunRecord {
	t.Helper()
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
		if record, err := readRun(path); err == nil && record.Pid != 0 {
			return record
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("waiting for running record %s", path)
	return RunRecord{}
}

func dialAttachFixture(t *testing.T, paths Paths, input bool) *net.UnixConn {
	t.Helper()
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		conn, err := awaitAttachSocket(paths)
		if err != nil {
			t.Fatal(err)
		}
		if err := attachToWorkload(conn, attachOptions(input, 0, terminalSize{})); err == nil {
			_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
			t.Cleanup(func() { conn.Close() })
			return conn
		}
		conn.Close()
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("fixture attach never accepted")
	return nil
}

func assertTerminalLine(t *testing.T, reader *bufio.Reader, expected string) {
	t.Helper()
	line, err := reader.ReadString('\n')
	if err != nil || strings.TrimRight(line, "\r\n") != expected {
		t.Fatalf("tty line=%q expected %q (err=%v)", line, expected, err)
	}
}
