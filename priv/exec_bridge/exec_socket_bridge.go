// exec_socket_bridge is the guest-side helper for Transport.ExecBridge.
// Stdin carries bytes to the socket peer. Stdout starts with OCB1, followed by
// frames with a one-byte type and a four-byte big-endian length. Type 0 carries
// at most 16 KiB of data. Type 1 carries no bytes and ends the output only.
package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"time"
)

const (
	dataFrame = 0
	eofFrame  = 1
	frameSize = 16 * 1024
)

func main() {
	network, address, ok := destination(os.Args[1:])
	if !ok {
		fmt.Fprintln(os.Stderr, "usage: exec_socket_bridge /absolute/unix/socket | --loopback-tcp PORT")
		os.Exit(2)
	}

	if err := bridge(network, address, os.Stdin, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func destination(args []string) (network, address string, ok bool) {
	if len(args) == 1 && filepath.IsAbs(args[0]) {
		return "unix", args[0], true
	}
	if len(args) == 2 && args[0] == "--loopback-tcp" {
		port, err := strconv.ParseUint(args[1], 10, 16)
		if err == nil && port > 0 && strconv.FormatUint(port, 10) == args[1] {
			return "tcp4", net.JoinHostPort("127.0.0.1", args[1]), true
		}
	}
	return "", "", false
}

type halfCloseConn interface {
	net.Conn
	CloseWrite() error
}

func bridge(network, address string, input io.Reader, output io.Writer) error {
	dialer := net.Dialer{Timeout: 5 * time.Second}
	connection, err := dialer.Dial(network, address)
	if err != nil {
		return fmt.Errorf("dial engine: %w", err)
	}
	defer connection.Close()

	peer, ok := connection.(halfCloseConn)
	if !ok {
		return errors.New("engine connection does not support half-close")
	}
	if err := write(output, []byte("OCB1")); err != nil {
		return fmt.Errorf("write protocol header: %w", err)
	}

	done := make(chan error, 2)
	go func() {
		if _, err := io.Copy(peer, input); err != nil {
			done <- fmt.Errorf("forward input: %w", err)
			return
		}
		if err := peer.CloseWrite(); err != nil {
			done <- fmt.Errorf("half-close peer input: %w", err)
			return
		}
		done <- nil
	}()
	go func() {
		done <- forwardOutput(output, peer)
	}()

	for range 2 {
		if err := <-done; err != nil {
			return err
		}
	}
	return nil
}

func forwardOutput(output io.Writer, peer io.Reader) error {
	frame := make([]byte, frameSize+5)
	for {
		size, err := peer.Read(frame[5:])
		if size > 0 {
			frame[0] = dataFrame
			binary.BigEndian.PutUint32(frame[1:5], uint32(size))
			if err := write(output, frame[:size+5]); err != nil {
				return fmt.Errorf("forward peer output: %w", err)
			}
		}

		if errors.Is(err, io.EOF) {
			frame[0] = eofFrame
			clear(frame[1:5])
			return write(output, frame[:5])
		}
		if err != nil {
			return fmt.Errorf("read peer output: %w", err)
		}
	}
}

func write(output io.Writer, data []byte) error {
	size, err := output.Write(data)
	if err == nil && size != len(data) {
		return io.ErrShortWrite
	}
	return err
}
