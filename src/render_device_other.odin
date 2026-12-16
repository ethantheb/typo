#+build !windows
package editor


// The GPU the renderer draws on, where it is known (Direct3D 11 only)
renderer_gpu :: proc() -> string {
	return ""
}
