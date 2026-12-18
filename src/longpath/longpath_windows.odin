#+build windows
package longpath

import "base:runtime"
import "core:strings"
import win "core:sys/windows"


// Paths this long and longer take the long form: MAX_PATH less room for an
// 8.3 name, the most CreateDirectoryW takes (as Rust's and Go's file calls do)
LONG_FROM :: win.MAX_PATH - 12


// The path for a Win32 call (temp unless `allocator`): as it is, or in the
// long form when it is too long for the call. nil if it isn't UTF-8
wide :: proc(path: string, allocator := context.temp_allocator) -> win.wstring {
	if fits(path) do return win.utf8_to_wstring(path, allocator)

	long := long_form(path, allocator)
	if long == nil do return nil
	return win.wstring(raw_data(long))
}


// The path for a core:os call: the path itself, or in the long form when it
// is too long for the system's calls (temp unless `allocator`)
utf8 :: proc(path: string, allocator := context.temp_allocator) -> string {
	if fits(path) do return path

	long := long_form(path, context.temp_allocator)
	if long == nil do return path

	text, err := win.utf16_to_utf8(long, allocator)
	if err != nil do return path
	return text
}


// Whether Win32 takes a path as it is: in the long form already, or absolute
// and short enough
@(private = "file")
fits :: proc(path: string) -> bool {
	if strings.has_prefix(path, `\\?\`) || strings.has_prefix(path, `\??\`) {
		return true
	}
	return absolute(path) && utf16_length(path) < LONG_FROM
}


// A path from a drive's root (`C:\`, `C:/`) or a share's (two separators)
@(private = "file")
absolute :: proc(path: string) -> bool {
	if len(path) >= 3 && path[1] == ':' && is_separator(path[2]) {
		return true
	}
	return len(path) >= 2 && is_separator(path[0]) && is_separator(path[1])
}


@(private = "file")
is_separator :: proc(c: u8) -> bool {
	return c == '\\' || c == '/'
}


// How many UTF-16 units a UTF-8 path takes
@(private = "file")
utf16_length :: proc(path: string) -> int {
	n := 0
	for b in transmute([]u8)path {
		if b & 0xC0 != 0x80 do n += 1 // a character's first byte
		if b >= 0xF0 do n += 1        // past U+FFFF: a surrogate pair
	}
	return n
}


// The path made absolute as the system makes it (separators, "." and "..",
// a name's trailing dots and spaces), with the long form's prefix when it is
// long. NUL-terminated beyond its end; nil if it can't be made
@(private = "file")
long_form :: proc(path: string, allocator: runtime.Allocator) -> []u16 {
	w := win.utf8_to_utf16(path, context.temp_allocator)
	if w == nil do return nil
	name := win.wstring(raw_data(w))

	// Absolute: its length with the NUL, then the path
	n := win.GetFullPathNameW(name, 0, nil, nil)
	if n == 0 do return nil
	buf := make([]u16, n, context.temp_allocator)
	got := win.GetFullPathNameW(name, n, win.wstring(raw_data(buf)), nil)
	if got == 0 || got >= n {
		return nil
	}
	full := buf[:got]

	// The prefix: none for a short path or one in the long form already
	prefix := ""
	rest := full
	switch {
	case len(full) < LONG_FROM:
	case starts_with(full, `\\?\`), starts_with(full, `\??\`):
	case starts_with(full, `\\.\`):
		prefix, rest = `\\?\`, full[4:]
	case starts_with(full, `\\`):
		prefix, rest = `\\?\UNC\`, full[2:]
	case len(full) >= 3 && full[1] == ':' && full[2] == '\\':
		prefix = `\\?\`
	}

	out := make([]u16, len(prefix) + len(rest) + 1, allocator)
	for c, i in transmute([]u8)prefix {
		out[i] = u16(c)
	}
	copy(out[len(prefix):], rest)
	return out[:len(out) - 1]
}


@(private = "file")
starts_with :: proc(w: []u16, prefix: string) -> bool {
	if len(w) < len(prefix) do return false

	for c, i in transmute([]u8)prefix {
		if w[i] != u16(c) do return false
	}
	return true
}
