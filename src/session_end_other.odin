#+build !windows
package editor

// Elsewhere nothing asks typo's window (see session_end.odin)
session_end_follow :: proc(window: rawptr) {}


session_end_refuse :: proc(reason: string) {}


session_end_allow :: proc() {}
