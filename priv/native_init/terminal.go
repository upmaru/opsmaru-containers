package main

import (
	"os"
	"syscall"
	"unsafe"
)

type terminalSize struct {
	rows, cols, x, y uint16
}

func terminalIOCTL(fd, command uintptr, value unsafe.Pointer) error {
	_, _, err := syscall.Syscall(syscall.SYS_IOCTL, fd, command, uintptr(value))
	if err != 0 {
		return err
	}
	return nil
}

func readTerminalSize(fd uintptr) (terminalSize, error) {
	var size terminalSize
	err := terminalIOCTL(fd, syscall.TIOCGWINSZ, unsafe.Pointer(&size))
	return size, err
}

func (size terminalSize) apply(fd uintptr) error {
	if size.rows == 0 || size.cols == 0 {
		return nil
	}
	return terminalIOCTL(fd, syscall.TIOCSWINSZ, unsafe.Pointer(&size))
}

func openPTY() (*os.File, *os.File, error) {
	// The master must support Go's poll deadlines when a descendant leaves
	// the slave open. Retain the original descriptor for terminal ioctls.
	fd, err := syscall.Open("/dev/ptmx", syscall.O_RDWR|syscall.O_CLOEXEC|syscall.O_NOCTTY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil, err
	}
	master := os.NewFile(uintptr(fd), "/dev/ptmx")
	path, err := unlockPTY(uintptr(fd))
	if err == nil {
		var slave *os.File
		slave, err = os.OpenFile(path, os.O_RDWR|syscall.O_NOCTTY, 0)
		if err == nil {
			return master, slave, nil
		}
	}
	master.Close()
	return nil, nil, err
}

func readTermios(fd uintptr) (syscall.Termios, error) {
	var modes syscall.Termios
	err := terminalIOCTL(fd, getTermios, unsafe.Pointer(&modes))
	return modes, err
}

func relayTerminal(fd uintptr, original syscall.Termios, input bool) (func(), error) {
	modes := original
	// The workload PTY already processed the output. Only an input
	// relay needs raw input and has to disable local signal generation.
	modes.Oflag &^= syscall.OPOST
	if input {
		modes.Lflag &^= syscall.ECHO | syscall.ECHONL | syscall.ICANON | syscall.ISIG | syscall.IEXTEN
		modes.Iflag &^= syscall.IGNBRK | syscall.BRKINT | syscall.PARMRK | syscall.ISTRIP | syscall.INLCR | syscall.IGNCR | syscall.ICRNL | syscall.IXON
		modes.Cflag &^= syscall.CSIZE | syscall.PARENB
		modes.Cflag |= syscall.CS8
		modes.Cc[syscall.VMIN], modes.Cc[syscall.VTIME] = 1, 0
	}
	err := terminalIOCTL(fd, setTermios, unsafe.Pointer(&modes))
	return func() { _ = terminalIOCTL(fd, setTermios, unsafe.Pointer(&original)) }, err
}
