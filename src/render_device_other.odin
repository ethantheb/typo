#+build !windows
package editor


// The GPU the renderer draws on, where it is known (Direct3D 11 only)
renderer_gpu :: proc() -> string {
	return ""
}


// Whether renderer_driver_works can check a driver: none here, so a driver
// fallen back from isn't gone back to until typo restarts
renderer_driver_probed :: proc(driver: string) -> bool {
	return false
}


renderer_driver_works :: proc(driver: string) -> bool {
	return false
}
