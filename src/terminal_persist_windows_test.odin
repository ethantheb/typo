#+build windows
package editor

import win "core:sys/windows"


// A path's 8.3 name (temp): the path itself where the volume makes none, ""
// if the system can't say
@(private)
eight_dot_three :: proc(path: string) -> string {
	long := win.utf8_to_wstring(path, context.temp_allocator)
	n := win.GetShortPathNameW(long, nil, 0)
	if n == 0 do return ""

	buf := make([]u16, n, context.temp_allocator)
	got := win.GetShortPathNameW(long, cstring16(raw_data(buf)), n)
	if got == 0 || got >= n {
		return ""
	}

	text, err := win.utf16_to_utf8(buf[:got], context.temp_allocator)
	return err == nil ? text : ""
}
