package main

import (
	"fmt"
	"syscall"
	"unsafe"
)

const getTermios, setTermios, disabledTerminalChar = syscall.TCGETS, syscall.TCSETS, 0

func unlockPTY(fd uintptr) (string, error) {
	var number uint32
	if err := terminalIOCTL(fd, syscall.TIOCGPTN, unsafe.Pointer(&number)); err != nil {
		return "", err
	}
	var unlock int32
	err := terminalIOCTL(fd, syscall.TIOCSPTLCK, unsafe.Pointer(&unlock))
	return fmt.Sprintf("/dev/pts/%d", number), err
}
