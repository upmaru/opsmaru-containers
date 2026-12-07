package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"syscall"
	"time"
)

const (
	attachWait      = 10 * time.Second
	attachHandshake = 2 * time.Second
	attachQueue     = 32
	attachPeers     = 8
	attachStart     = 'a'
	attachReady     = 'r'
	attachInput     = 'i'
	attachEOF       = 'e'
	attachResize    = 'w'
)

type attachPacket struct {
	kind byte
	data []byte
}

func readAttachPacket(reader io.Reader) (attachPacket, error) {
	var header [5]byte
	if _, err := io.ReadFull(reader, header[:]); err != nil {
		return attachPacket{}, err
	}
	size := binary.BigEndian.Uint32(header[1:])
	if size > recordMax {
		return attachPacket{}, errors.New("oversized attach packet")
	}
	packet := attachPacket{header[0], make([]byte, size)}
	_, err := io.ReadFull(reader, packet.data)
	if err == io.EOF {
		err = io.ErrUnexpectedEOF
	}
	return packet, err
}

func writeAttachPacket(writer io.Writer, packet attachPacket) error {
	if len(packet.data) > recordMax {
		return errors.New("oversized attach packet")
	}
	frame := make([]byte, 5+len(packet.data))
	frame[0] = packet.kind
	binary.BigEndian.PutUint32(frame[1:5], uint32(len(packet.data)))
	copy(frame[5:], packet.data)
	n, err := writer.Write(frame)
	if err == nil && n != len(frame) {
		return io.ErrShortWrite
	}
	return err
}

func encodeTerminalSize(size terminalSize) []byte {
	data := make([]byte, 4)
	binary.BigEndian.PutUint16(data[:2], size.rows)
	binary.BigEndian.PutUint16(data[2:], size.cols)
	return data
}

func decodeTerminalSize(data []byte) terminalSize {
	return terminalSize{rows: binary.BigEndian.Uint16(data[:2]), cols: binary.BigEndian.Uint16(data[2:])}
}

func attachOptions(input bool, run uint32, size terminalSize) []byte {
	options := make([]byte, 5, 9)
	if input {
		options[0] = 1
	}
	binary.BigEndian.PutUint32(options[1:], run)
	return append(options, encodeTerminalSize(size)...)
}

func attachPath(paths Paths) string {
	return filepath.Join(paths.State, "attach.sock")
}

func validateAttachState(paths Paths) error {
	info, err := os.Lstat(paths.State)
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode().Perm()&0o077 != 0 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		return errors.New("unsafe attach state directory")
	}
	return nil
}

func takeAttachDirective(paths Paths) (bool, error) {
	if err := validateAttachState(paths); err != nil {
		return false, err
	}
	path := filepath.Join(paths.State, "start.json")
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	file := os.NewFile(uintptr(fd), path)
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return false, err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o022 != 0 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		return false, errors.New("unsafe attach start directive")
	}
	data, err := io.ReadAll(io.LimitReader(file, 1025))
	if err != nil {
		return false, err
	}
	var directive struct {
		Await *bool `json:"await_attach"`
	}
	if len(data) > 1024 || decodeStrict(data, &directive) != nil || directive.Await == nil {
		return false, errors.New("start.json requires one await_attach boolean")
	}
	if err := os.Remove(path); err != nil {
		return false, err
	}
	return *directive.Await, nil
}

// One attach hub serves a single run. Each helper gets a bounded output
// queue. Slow or detached helpers never prevent logging or workload exit.
type attachHub struct {
	run        uint32
	listener   *net.UnixListener
	input      *os.File
	terminal   *os.File
	stdinOnce  bool
	ready      chan struct{}
	acceptDone chan struct{}
	stopping   chan struct{}
	mu         sync.Mutex
	peers      map[*attachPeer]bool // false during handshake
	inputPeer  *attachPeer
	inputUsed  bool
}

type attachPeer struct {
	conn   *net.UnixConn
	output chan attachPacket
	done   chan struct{}
}

func openAttach(paths Paths, run uint32, spec Spec, input, terminal *os.File) (*attachHub, error) {
	path := attachPath(paths)
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
			return nil, errors.New("attach socket path is already in use")
		}
		if err := os.Remove(path); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		listener.Close()
		return nil, err
	}
	hub := &attachHub{
		run: run, listener: listener, input: input, terminal: terminal, stdinOnce: spec.StdinOnce,
		ready: make(chan struct{}, 1), acceptDone: make(chan struct{}), stopping: make(chan struct{}),
		peers: make(map[*attachPeer]bool),
	}
	go hub.accept()
	return hub, nil
}

func (hub *attachHub) accept() {
	defer close(hub.acceptDone)
	for {
		conn, err := hub.listener.AcceptUnix()
		if err != nil {
			return
		}
		hub.mu.Lock()
		if len(hub.peers) < attachPeers {
			peer := &attachPeer{conn, make(chan attachPacket, attachQueue), make(chan struct{})}
			hub.peers[peer] = false
			go hub.serve(peer)
		} else {
			conn.Close()
		}
		hub.mu.Unlock()
	}
}

func (hub *attachHub) serve(peer *attachPeer) {
	defer close(peer.done)
	defer peer.conn.Close()
	defer func() {
		hub.mu.Lock()
		delete(hub.peers, peer)
		hub.mu.Unlock()
	}()

	_ = peer.conn.SetReadDeadline(time.Now().Add(attachHandshake))
	request, err := readAttachPacket(peer.conn)
	if err != nil || request.kind != attachStart || len(request.data) != 9 || request.data[0] > 1 {
		return
	}
	run := binary.BigEndian.Uint32(request.data[1:5])
	if run != 0 && run != hub.run {
		return
	}
	_ = peer.conn.SetReadDeadline(time.Time{})

	input := request.data[0] == 1
	if !hub.register(peer, input, decodeTerminalSize(request.data[5:])) {
		return
	}
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		defer peer.conn.Close()
		for packet := range peer.output {
			if writeAttachPacket(peer.conn, packet) != nil {
				return
			}
		}
	}()
	hub.receiveInput(peer, input)
	if input {
		hub.releaseInput(peer)
	}
	hub.mu.Lock()
	// Closing here is safe if stop has not already closed this queue.
	if hub.peers[peer] {
		close(peer.output)
		hub.peers[peer] = false
		// A session ending independently must not wait for a slow reader.
		_ = peer.conn.SetWriteDeadline(time.Now().Add(drainTimeout))
	}
	hub.mu.Unlock()
	<-writerDone
}

func (hub *attachHub) register(peer *attachPeer, input bool, size terminalSize) bool {
	hub.mu.Lock()
	defer hub.mu.Unlock()
	select {
	case <-hub.stopping:
		return false
	default:
	}
	if input && (hub.input == nil || hub.inputPeer != nil || hub.stdinOnce && hub.inputUsed) {
		return false
	}
	if hub.terminal != nil {
		if err := onTerminal(hub.terminal, size.apply); err != nil {
			return false
		}
	}
	peer.output <- attachPacket{kind: attachReady}
	hub.peers[peer] = true
	if input {
		hub.inputPeer = peer
		hub.inputUsed = true
		select {
		case hub.ready <- struct{}{}:
		default:
		}
	}
	return true
}

func (hub *attachHub) receiveInput(peer *attachPeer, input bool) {
	for {
		packet, err := readAttachPacket(peer.conn)
		if err != nil {
			return
		}
		switch {
		case packet.kind == attachResize && hub.terminal != nil && len(packet.data) == 4:
			if err := onTerminal(hub.terminal, decodeTerminalSize(packet.data).apply); err != nil {
				return
			}
		case packet.kind == attachInput && input && len(packet.data) != 0:
			if hub.writeInput(packet.data) != nil {
				return
			}
		case packet.kind == attachEOF && input && len(packet.data) == 0:
			input = false
			hub.releaseInput(peer)
		default:
			return
		}
	}
}

func (hub *attachHub) writeInput(data []byte) error {
	if err := hub.input.SetWriteDeadline(time.Now().Add(attachWait)); err != nil {
		return err
	}
	_, err := hub.input.Write(data)
	return err
}

func (hub *attachHub) releaseInput(peer *attachPeer) {
	hub.mu.Lock()
	isOwner := hub.inputPeer == peer
	hub.mu.Unlock()
	if !isOwner {
		return
	}
	// Keep ownership until the one-time EOF write is completed; a new
	// helper must not be able to inject input before it.
	if hub.stdinOnce {
		if hub.terminal == nil {
			hub.input.Close()
		} else {
			// A PTY cannot be half-closed. A canonical terminal honors VEOF.
			// A raw terminal is left open, just as on an ordinary detach.
			var eof byte
			enabled := false
			_ = onTerminal(hub.terminal, func(fd uintptr) error {
				modes, err := readTermios(fd)
				eof = modes.Cc[syscall.VEOF]
				enabled = err == nil && modes.Lflag&syscall.ICANON != 0 && eof != disabledTerminalChar
				return err
			})
			if enabled {
				// The first VEOF can deliver a pending partial line.
				// The second makes the next read see EOF.
				_ = hub.writeInput([]byte{eof, eof})
			}
		}
	}
	hub.mu.Lock()
	hub.inputPeer = nil
	hub.mu.Unlock()
}

func (hub *attachHub) publish(stream byte, data []byte) {
	if hub == nil {
		return
	}
	hub.mu.Lock()
	defer hub.mu.Unlock()
	var packet attachPacket
	for peer, active := range hub.peers {
		if !active {
			continue
		}
		if packet.data == nil {
			packet = attachPacket{stream, slices.Clone(data)}
		}
		select {
		case peer.output <- packet:
		default:
			peer.conn.Close()
		}
	}
}

func (hub *attachHub) close(deadline time.Time) {
	if hub == nil {
		return
	}
	close(hub.stopping)
	hub.listener.Close()
	<-hub.acceptDone
	hub.mu.Lock()
	peers := make([]*attachPeer, 0, len(hub.peers))
	for peer, active := range hub.peers {
		peers = append(peers, peer)
		if active {
			peer.conn.SetDeadline(deadline)
			_ = peer.conn.CloseRead()
			close(peer.output)
			hub.peers[peer] = false
		} else {
			peer.conn.Close()
		}
	}
	hub.mu.Unlock()
	if hub.input != nil {
		hub.input.Close()
	}
	for _, peer := range peers {
		<-peer.done
	}
}

func onTerminal(terminal *os.File, operation func(uintptr) error) error {
	var operationErr error
	raw, err := terminal.SyscallConn()
	if err != nil {
		return err
	}
	if err := raw.Control(func(fd uintptr) { operationErr = operation(fd) }); err != nil {
		return err
	}
	return operationErr
}

func waitForAttach(hub *attachHub, spec Spec, wait time.Duration, signals <-chan os.Signal, calls <-chan controlCall) (bool, syscall.Signal) {
	timer := time.NewTimer(wait)
	defer timer.Stop()
	for {
		select {
		case <-hub.ready:
			return false, 0
		case <-timer.C:
			return true, 0
		case received := <-signals:
			if received == syscall.SIGTERM {
				stop, _ := parseSignal(spec.StopSignal)
				return false, stop
			}
			if received == syscall.SIGCHLD {
				reap(&child{}, nil)
			}
		case call := <-calls:
			if cancelPendingStart(spec, call, "container is waiting for attach") {
				name := call.request.Signal
				if name == "" {
					name = spec.StopSignal
				}
				stop, _ := parseSignal(name)
				return false, stop
			}
		}
	}
}

func awaitAttachSocket(paths Paths) (*net.UnixConn, error) {
	deadline := time.Now().Add(attachWait)
	for {
		conn, err := net.DialTimeout("unix", attachPath(paths), time.Until(deadline))
		if err == nil {
			return conn.(*net.UnixConn), nil
		}
		if (!errors.Is(err, syscall.ENOENT) && !errors.Is(err, syscall.ECONNREFUSED)) || time.Until(deadline) <= 0 {
			return nil, fmt.Errorf("connect to workload attach socket: %w", err)
		}
		time.Sleep(20 * time.Millisecond)
	}
}
