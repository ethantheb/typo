#+build linux, darwin, freebsd, openbsd, netbsd
package cli

// A program started from a terminal prints to it as it is


attach_console :: proc() {}
detach_console :: proc() {}
allow_foreground :: proc(pid: int) {}
