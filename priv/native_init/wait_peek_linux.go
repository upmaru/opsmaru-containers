package main

import "unsafe"

// Linux aligns the siginfo_t union containing si_pid to a pointer boundary.
const waitPIDField = 3 + unsafe.Sizeof(uintptr(0))/8
