#+build !windows
package longpath


// The path for a core:os call: as it is
utf8 :: proc(path: string, allocator := context.temp_allocator) -> string {
	return path
}
