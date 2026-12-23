#+build !windows
package editor

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"

// Elsewhere the window keeps the system's frame (see window_frame.odin)
frame_platform_init :: proc(window: ^sdl.Window) -> bool {
	return false
}


frame_platform_border :: proc(color: clay.Color) {}


frame_platform_gap :: proc() {}


frame_platform_hit :: proc(p: [2]f32) -> (Frame_Hit, bool) {
	return .Client, false
}


frame_platform_move :: proc(p: [2]f32) -> bool {
	return false
}


frame_platform_press :: proc(p: [2]f32, right: bool) -> bool {
	return false
}
