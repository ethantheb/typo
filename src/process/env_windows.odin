#+build windows
package process

import "core:strings"
import win "core:sys/windows"


// A variable's value, "" if it isn't set. os.get_env asks for its size, then
// reads it, and crashes when another thread made it longer between the two
// (the tests and the perf suite change PATH while others look programs up)
@(private)
env_value :: proc(name: string, allocator := context.allocator) -> string {
	wname := win.utf8_to_wstring(name, context.temp_allocator)

	room := u32(2048)
	for {
		// The characters read, or the size it needs when `buf` is too small
		buf := make([]u16, room, context.temp_allocator)
		n := win.GetEnvironmentVariableW(wname, raw_data(buf), room)
		if n < room {
			value, _ := win.utf16_to_utf8(buf[:n], context.temp_allocator)
			return strings.clone(value, allocator)
		}
		room = n + 1
	}
}
