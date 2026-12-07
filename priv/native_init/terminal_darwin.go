package main

import (
	"bytes"
	"syscall"
	"unsafe"
)

const getTermios, setTermios, disabledTerminalChar = syscall.TIOCGETA, syscall.TIOCSETA, 0xff

func unlockPTY(fd uintptr) (string, error) {
	if err := terminalIOCTL(fd, syscall.TIOCPTYGRANT, nil); err != nil {
		return "", err
	}
	if err := terminalIOCTL(fd, syscall.TIOCPTYUNLK, nil); err != nil {
		return "", err
	}
	var name [128]byte
	err := terminalIOCTL(fd, syscall.TIOCPTYGNAME, unsafe.Pointer(&name[0]))
	path, _, _ := bytes.Cut(name[:], []byte{0})
	return string(path), err
}
