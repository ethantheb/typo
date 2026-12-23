package cli

// A place in a file named on the command line, as compilers and other
// editors write it (`code -g`, `zed`, `subl`): file:line or file:line:column,
// 1-based, the column in characters

import "core:os"
import "core:strings"


// "path:line:column" or "path:line" as its parts (0 for a part not given);
// anything else is all path. Only digits count. A drive's colon (C:\x,
// \\?\C:\x) is never a place's, so "C:12" is the drive-relative path it reads
// as. A file whose name really ends in ":12" is put back by resolve_places
split_place :: proc(s: string) -> (path: string, line, column: int) {
	path = s
	numbers: [2]int
	found := 0
	for found < 2 {
		colon := strings.last_index_byte(path, ':')
		if colon < 0 || is_drive_colon(path, colon) {
			break
		}

		n, ok := parse_count(path[colon + 1:])
		if !ok do break

		numbers[found] = n
		found += 1
		path = path[:colon]
	}

	switch found {
	case 1: line = numbers[0]
	case 2: line, column = numbers[1], numbers[0]
	}
	return
}


// Whether the colon at `at` is a drive's: "C:" at the start, or after the
// long form's prefix (\\?\C:, \\.\C:). Only on Windows
@(private = "file")
is_drive_colon :: proc(path: string, at: int) -> bool {
	when ODIN_OS != .Windows {
		return false
	}

	prefix := path[:max(at - 1, 0)]
	long_form := prefix == `\\?\` || prefix == `\\.\` || prefix == `//?/` || prefix == `//./`
	if at != 1 && !(at == 5 && long_form) {
		return false
	}

	c := path[at - 1]
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}


// Digits only, saturating instead of overflowing
@(private = "file")
parse_count :: proc(s: string) -> (n: int, ok: bool) {
	if s == "" do return 0, false

	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}

		digit := int(c - '0')
		n = n > (max(int) - digit) / 10 ? max(int) : n * 10 + digit
	}
	return n, true
}


// Puts back a path whose name really ends in what read as a place: the path
// as typed is there (a file named "notes:12" on Linux). Run before typo leaves
// the folder it was started in, as the paths may be relative to it
resolve_places :: proc(args: ^Args) {
	for &place, i in args.places {
		if place == {} do continue

		typed := args.typed[i]
		if os.exists(typed) {
			args.paths[i] = typed
			place = {}
		}
	}
}
