package main

// Darwin's siginfo_t places si_pid directly after the initial three ints.
const waitPIDField = 3
