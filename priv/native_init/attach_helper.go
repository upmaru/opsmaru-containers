package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"syscall"
	"time"
)

func runAttach(paths Paths, args []string) int {
	flags := flag.NewFlagSet("attach", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	input := flags.Bool("stdin", false, "relay input")
	var run uint32
	flags.Func("run", "require a specific workload run", func(value string) error {
		number, err := strconv.ParseUint(value, 10, 32)
		if err != nil || number == 0 {
			return errors.New("run must be a positive 32-bit integer")
		}
		run = uint32(number)
		return nil
	})
	if err := flags.Parse(args); err != nil || flags.NArg() != 0 {
		fmt.Fprintln(os.Stderr, "usage: init attach [--stdin] [--run N]")
		return 2
	}
	if err := relayAttach(paths, *input, run, os.Stdin, os.Stdout, os.Stderr); err != nil {
		warn("attach: %v", err)
		return 1
	}
	return 0
}

func relayAttach(paths Paths, input bool, run uint32, stdin, stdout, stderr *os.File) error {
	conn, err := awaitAttachSocket(paths)
	if err != nil {
		return err
	}
	defer conn.Close()
	signals := make(chan os.Signal, 4)
	signal.Notify(signals, syscall.SIGWINCH, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGINT)
	defer signal.Stop(signals)

	terminal := stdout
	if input {
		terminal = stdin
	}
	size, ttyErr := readTerminalSize(terminal.Fd())
	if ttyErr == nil {
		modes, err := readTermios(terminal.Fd())
		if err != nil {
			return err
		}
		restore, err := relayTerminal(terminal.Fd(), modes, input)
		if err != nil {
			return err
		}
		defer restore()
	}
	if err := attachToWorkload(conn, attachOptions(input, run, size)); err != nil {
		return err
	}

	var writes sync.Mutex
	send := func(packet attachPacket) error {
		writes.Lock()
		defer writes.Unlock()
		_ = conn.SetWriteDeadline(time.Now().Add(attachWait))
		return writeAttachPacket(conn, packet)
	}
	if input {
		go relayAttachInput(stdin, send)
	}
	result := make(chan error, 1)
	go func() { result <- relayAttachOutput(conn, stdout, stderr) }()
	for {
		select {
		case err := <-result:
			return err
		case received := <-signals:
			if received != syscall.SIGWINCH {
				return nil
			}
			if size, err := readTerminalSize(terminal.Fd()); ttyErr == nil && err == nil {
				if err := send(attachPacket{attachResize, encodeTerminalSize(size)}); err != nil {
					return err
				}
			}
		}
	}
}

func attachToWorkload(conn *net.UnixConn, options []byte) error {
	_ = conn.SetDeadline(time.Now().Add(attachHandshake))
	if err := writeAttachPacket(conn, attachPacket{attachStart, options}); err != nil {
		return err
	}
	response, err := readAttachPacket(conn)
	if err != nil || response.kind != attachReady || len(response.data) != 0 {
		return errors.New("workload did not accept attach")
	}
	return conn.SetDeadline(time.Time{})
}

func relayAttachInput(stdin io.Reader, send func(attachPacket) error) {
	buffer := make([]byte, recordMax)
	for {
		n, err := stdin.Read(buffer)
		if n != 0 && send(attachPacket{attachInput, buffer[:n]}) != nil {
			return
		}
		if err != nil {
			_ = send(attachPacket{kind: attachEOF})
			return
		}
	}
}

func relayAttachOutput(reader io.Reader, stdout, stderr io.Writer) error {
	for {
		packet, err := readAttachPacket(reader)
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		var writer io.Writer
		switch packet.kind {
		case streamStdout:
			writer = stdout
		case streamStderr:
			writer = stderr
		default:
			return errors.New("unexpected attach output packet")
		}
		if _, err := writer.Write(packet.data); err != nil {
			return err
		}
	}
}
