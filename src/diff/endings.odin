package diff

// Line endings, which the diff doesn't count. Lines a hunk carries from one
// text to another (reverting, staging or unstaging it) take the other text's
// line ending when it has one kind, so a file keeps its own whatever the
// version on the other side has; into a text with both kinds (or none) they
// go as they are

import "core:bytes"


// The line endings a text has
Endings :: enum u8 {
	None,  // no line break
	LF,
	CRLF,
	Mixed, // both
}


// The line endings of a text
endings :: proc(text: []u8) -> Endings {
	lf, crlf := false, false

	start := 0
	for start < len(text) {
		at := bytes.index_byte(text[start:], '\n')
		if at < 0 do break

		end := start + at
		if end > 0 && text[end - 1] == '\r' {
			crlf = true
		} else {
			lf = true
		}
		if lf && crlf {
			return .Mixed
		}
		start = end + 1
	}

	switch {
	case crlf: return .CRLF
	case lf:   return .LF
	}
	return .None
}


// Text with each line ending `to`'s, in `allocator`: as it was for .None or
// .Mixed, which have no one kind to take
with_endings :: proc(text: []u8, to: Endings, allocator := context.allocator) -> []u8 {
	if to == .None || to == .Mixed {
		return bytes.clone(text, allocator)
	}

	out := make([dynamic]u8, 0, len(text) + len(text) / 16, allocator)
	newline := to == .CRLF ? "\r\n" : "\n"

	start := 0
	for start < len(text) {
		at := bytes.index_byte(text[start:], '\n')
		if at < 0 {
			append(&out, ..text[start:])
			break
		}

		// The line without its "\r\n" or "\n", then the line ending wanted
		end := start + at
		content := end
		if content > start && text[content - 1] == '\r' {
			content -= 1
		}
		append(&out, ..text[start:content])
		append(&out, newline)
		start = end + 1
	}
	return out[:]
}
