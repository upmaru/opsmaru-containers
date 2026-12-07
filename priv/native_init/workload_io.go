package main

import (
	"os"
	"syscall"
)

type workloadIO struct {
	child    [3]*os.File
	output   [2]*os.File
	input    *os.File
	terminal *os.File
}

func openWorkloadIO(spec Spec) (*workloadIO, error) {
	streams := &workloadIO{}
	if spec.TTY {
		master, slave, err := openPTY()
		if err != nil {
			return nil, err
		}
		streams.child = [3]*os.File{slave, slave, slave}
		streams.output[0], streams.terminal = master, master
		if spec.OpenStdin {
			streams.input = master
		}
		return streams, nil
	}
	var err error
	if spec.OpenStdin {
		streams.child[0], streams.input, err = os.Pipe()
	} else {
		streams.child[0], err = os.Open(os.DevNull)
	}
	if err != nil {
		return nil, err
	}
	for i := range streams.output {
		streams.output[i], streams.child[i+1], err = os.Pipe()
		if err != nil {
			streams.closeChild()
			streams.closeParent()
			return nil, err
		}
	}
	return streams, nil
}

func (streams *workloadIO) closeChild() {
	if streams.terminal != nil {
		streams.child[0].Close()
		return
	}
	for _, file := range streams.child {
		if file != nil {
			file.Close()
		}
	}
}

func (streams *workloadIO) closeParent() {
	for _, file := range streams.output {
		if file != nil {
			file.Close()
		}
	}
	if streams.input != nil && streams.input != streams.terminal {
		streams.input.Close()
	}
}

func (streams *workloadIO) copiers(run uint32, logger *Logger, attach *attachHub) [2]*copier {
	var copiers [2]*copier
	for i, file := range streams.output {
		if file != nil {
			copiers[i] = startCopier(file, byte(streamStdout+i), run, logger, attach)
		}
	}
	return copiers
}

func (streams *workloadIO) processAttributes(credential *syscall.Credential, restart bool) *syscall.SysProcAttr {
	attr := &syscall.SysProcAttr{Credential: credential}
	if streams.terminal != nil {
		attr.Setsid, attr.Setctty = true, true
		// Descriptor zero in the child is the terminal slave.
		attr.Ctty = 0
	} else {
		attr.Setpgid = restart
	}
	return attr
}
