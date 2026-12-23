package plugins

// A question's text (a column with `whole`) as it is shown: nothing in it is
// left out or drawn so it can't be seen. What has no look of its own, and what
// would turn the text around, shows as its code

import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"


// The longest run of spaces drawn as spaces, in columns: enough for
// indentation, while a longer one would push what follows out of sight
@(private = "file")
BLANKS_MOST :: 40


// A question's text: as clean_text makes it, but what can't be seen is marked,
// not left out: a character as `<U+200B>`, a byte that isn't UTF-8 as `<0xFF>`,
// a long run of spaces or tabs as `<4000 spaces>`
@(private)
visible_text :: proc(
	s: string,
	allocator := context.allocator,
	keep_tabs := false,
) -> string {
	sb := strings.builder_make(0, len(s), allocator)
	before: rune
	for i := 0; i < len(s); {
		if s[i] == ' ' || s[i] == '\t' {
			i += write_blanks(&sb, s[i:])
			before = ' '
			continue
		}

		r, size := utf8.decode_rune(s[i:])
		size = max(size, 1)
		switch {
		case r == utf8.RUNE_ERROR && size == 1:
			fmt.sbprintf(&sb, "<0x%02X>", s[i])
		case r == '\r' && i + 1 < len(s) && s[i + 1] == '\n':
			// A line break's, as in any text
		case r != '\n' && unseen(r, before):
			fmt.sbprintf(&sb, "<U+%04X>", int(r))
		case:
			strings.write_string(&sb, s[i:][:size])
		}
		before = r
		i += size
	}
	if keep_tabs || strings.index_byte(s, '\t') < 0 {
		return strings.to_string(sb)
	}

	out := strings.builder_make(0, len(sb.buf), allocator)
	write_expanded(&out, strings.to_string(sb), nil)
	return strings.to_string(out)
}


// What a question's text has that its reader is told of: the characters shown
// as codes, the longest run of blanks, in columns, and what is written like one
// of those marks but is the text's own
@(private)
marked_in :: proc(s: string) -> (codes, blanks, alike: int) {
	before: rune
	for i := 0; i < len(s); {
		if like_mark(s[i:]) do alike += 1
		if s[i] == ' ' || s[i] == '\t' {
			run := blank_run(s[i:])
			blanks = max(blanks, run.columns)
			before = ' '
			i += run.bytes
			continue
		}

		r, size := utf8.decode_rune(s[i:])
		size = max(size, 1)
		ends_line := r == '\r' && i + 1 < len(s) && s[i + 1] == '\n'
		invalid := r == utf8.RUNE_ERROR && size == 1
		if invalid || (r != '\n' && !ends_line && unseen(r, before)) {
			codes += 1
		}
		before = r
		i += size
	}
	return codes, blanks > BLANKS_MOST ? blanks : 0, alike
}


// Whether a text starts with what could be taken for one of typo's marks:
// `<U+202E>`, `<0xFF>` or `<300 spaces>`, in capitals or not, with any blanks
@(private = "file")
like_mark :: proc(s: string) -> bool {
	if len(s) == 0 || s[0] != '<' {
		return false
	}

	rest := after_blanks(s[1:])
	if len(rest) > 2 && (starts_as(rest, "u+") || starts_as(rest, "0x")) {
		return closes(rest[2:], is_hex)
	}

	digits := 0
	for digits < len(rest) && '0' <= rest[digits] && rest[digits] <= '9' {
		digits += 1
	}
	words := after_blanks(rest[digits:])
	if digits == 0 do return false
	return (starts_as(words, "space") || starts_as(words, "tab")) && closes(words, is_word)
}


@(private = "file")
after_blanks :: proc(s: string) -> string {
	return s[blank_run(s).bytes:]
}


// Whether a text starts so, in capitals or not (`start` has none)
@(private = "file")
starts_as :: proc(s, start: string) -> bool {
	return len(s) >= len(start) && strings.equal_fold(s[:len(start)], start)
}


// Whether a ">" follows characters of a kind, one at least
@(private = "file")
closes :: proc(s: string, of: proc(c: u8) -> bool) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == '>' do return i > 0
		if !of(s[i]) do return false
	}
	return false
}


@(private = "file")
is_hex :: proc(c: u8) -> bool {
	switch c {
	case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F', ' ', '\t':
		return true
	}
	return false
}


@(private = "file")
is_word :: proc(c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', ' ', '\t':
		return true
	}
	return false
}


@(private = "file")
Blank_Run :: struct {
	bytes, columns: int,
	spaces, tabs:   int,
}


// The spaces and tabs a text starts with
@(private = "file")
blank_run :: proc(s: string) -> (run: Blank_Run) {
	for run.bytes < len(s) {
		switch s[run.bytes] {
		case ' ':
			run.spaces += 1
		case '\t':
			run.tabs += 1
		case:
			return
		}
		run.bytes += 1
		run.columns = run.spaces + run.tabs * TAB_WIDTH
	}
	return
}


// Writes the spaces and tabs a text starts with, a long run as how many there
// are. Returns their bytes
@(private = "file")
write_blanks :: proc(sb: ^strings.Builder, s: string) -> int {
	run := blank_run(s)
	switch {
	case run.columns <= BLANKS_MOST:
		strings.write_string(sb, s[:run.bytes])
	case run.tabs == 0:
		fmt.sbprintf(sb, "<%d spaces>", run.spaces)
	case run.spaces == 0:
		fmt.sbprintf(sb, "<%d tabs>", run.tabs)
	case:
		fmt.sbprintf(sb, "<%d spaces and tabs>", run.bytes)
	}
	return run.bytes
}


// Whether a character, after `before`, doesn't show for what it is: one of
// Unicode's that aren't drawn (controls, formats, private and unassigned ones),
// a space that isn't the space, one drawn blank, or a right-to-left letter (a
// line starting with one is laid out from the right, the Latin text on it too)
@(private = "file")
unseen :: proc(r, before: rune) -> bool {
	ascii := r >= ' ' && r < 0x7f
	drawn := unicode.is_graphic(r) && !unicode.is_space(r)
	if ascii do return false
	if !drawn do return true
	if right_to_left(r) do return true

	switch r {
	case 0xfe0e, 0xfe0f:
		// How the emoji before it is drawn
		return before < 0x80 || !unicode.is_symbol(before)
	case 0x034f, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b ..= 0x180f, 0x2800, 0x3164,
	     0xfe00 ..= 0xfe0d, 0xffa0, 0xfffc, 0x13441, 0x13442, 0x1d159, 0xe0100 ..= 0xe01ef:
		// Fillers, blanks and variation selectors, which are letters, marks and
		// symbols by their category
		return true
	}
	return false
}


// Whether a character is in one of the blocks Unicode keeps for scripts written
// from the right
@(private = "file")
right_to_left :: proc(r: rune) -> bool {
	switch r {
	case 0x0590 ..= 0x08ff, 0xfb1d ..= 0xfdff, 0xfe70 ..= 0xfeff, 0x10800 ..= 0x10fff,
	     0x1e800 ..= 0x1efff:
		return true
	}
	return false
}
