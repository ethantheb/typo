package lsp

// Positions and file URIs. typo counts columns in bytes; a server counts them
// in UTF-16 code units unless it agreed to UTF-8 when initialized. In text that
// isn't valid UTF-8, what a column counts depends on how the server read the
// text (Reading)

import "core:strings"
import "core:unicode/utf8"

import "../bom"
import "../buffer"


Encoding :: enum {
	UTF16,
	UTF8,
}

// How a server read text that may not be valid UTF-8, which decides what its
// columns count there. Valid UTF-8 reads the same either way, and Raw counts
// it quicker
Reading :: enum {
	// A file the server read itself: in UTF-8 columns are its bytes, as clangd
	// and gopls count them; in UTF-16 a character is as long as its first byte
	// says, as clangd counts (gopls counts a byte that starts no character as
	// one unit, as Decoded does: no count suits every server)
	Raw,
	// A document typo sent: each byte that starts no character went as U+FFFD
	// (json_write.odin), three bytes in UTF-8 and one UTF-16 unit
	Decoded,
}

Position :: struct {
	line:      int `json:"line"`,
	character: int `json:"character"`,
}

Range :: struct {
	start: Position `json:"start"`,
	end:   Position `json:"end"`,
}


// The server's column for byte column `col` of a line typo sent: the units of
// the characters that end by `col`, so a column inside one is its start.
// `line` is the whole line (or the text from its start on), as what follows
// `col` says whether a character goes past it
to_column :: proc(line: string, col: int, enc: Encoding) -> int {
	assert(col <= len(line), "to_column takes the whole line")

	r := string_reader(line)
	return units_before(&r, 0, max(col, 0), enc, .Decoded, nil)
}


// The byte column of the server's `column` in a line's text, clamped to the
// line and never inside a character (a column inside one is after it)
from_column :: proc(line: string, column: int, enc: Encoding, reading: Reading) -> int {
	r := string_reader(line)
	return offset_in(&r, 0, column, enc, reading)
}


// A position in a file the server read itself, whose byte order mark its first
// line's columns count (as gopls and clangd do), in the file's text without it
after_mark :: proc(p: Position, enc: Encoding) -> Position {
	if p.line != 0 do return p

	mark := enc == .UTF8 ? len(bom.MARK) : 1
	return {0, max(p.character - mark, 0)}
}


// --- In a document -----------------------------------------------------------------

// A document offset as a server's position; an offset inside a character is
// the character's start. With a mark (one for a run of edits) later positions
// on the line count on from points this one counted
position_at :: proc(
	b: ^buffer.Buffer,
	offset: int,
	enc: Encoding,
	reading: Reading,
	mark: ^Line_Mark = nil,
) -> Position {
	offset := clamp(offset, 0, buffer.length(b))
	line := buffer.offset_to_line(b, offset)
	start := buffer.line_start(b, line)

	// Read through what follows it, as a character may go past it
	r := Line_Reader{b = b, end = min(offset + 3, buffer.length(b))}
	if reading == .Raw && enc == .UTF8 {
		lead, _ := char_around(&r, start, offset)
		return {line, lead - start}
	}

	// A mark of another line counts from this one's start
	if mark != nil {
		same := mark.set && mark.line == line && mark.start == start && mark.reading == reading
		if !same {
			clear(&mark.points)
			mark.line = line
			mark.start = start
			mark.reading = reading
			mark.near = {start, 0}
			mark.set = true
		}
	}
	return {line, units_before(&r, start, offset, enc, reading, mark)}
}


// A server's position as a document offset, clamped to its line and the
// document, never inside a character (a column inside one is after it)
offset_at :: proc(b: ^buffer.Buffer, p: Position, enc: Encoding, reading: Reading) -> int {
	if p.line < 0 do return 0
	if p.line >= buffer.line_count(b) do return buffer.length(b)

	start := buffer.line_start(b, p.line)
	r := Line_Reader{b = b, end = buffer.line_end(b, p.line)}
	return offset_in(&r, start, p.character, enc, reading)
}


// Points of a line with the units before them counted, kept through a run of
// edits so each position on the line counts on from the nearest one before it
// rather than from the line's start (many carets on one long line, the edits
// going forward or, undone, back)
Line_Mark :: struct {
	line:    int,
	start:   int, // where the line starts
	reading: Reading,
	set:     bool,
	near:    Line_Point,          // MARK_GAP or more before the last position
	points:  [dynamic]Line_Point, // MARK_SPACING or more apart, in order
}

Line_Point :: struct {
	at:    int, // a character's start
	units: int, // before it
}

// How far past a point an edit may change how the characters before it read:
// a character's first byte reads at most three more
@(private = "file")
MARK_GAP :: 3

// The most a position counts past the nearest point, going back
@(private = "file")
MARK_SPACING :: 4096


// A mark for a run of edits, its points in the temp allocator
line_mark :: proc() -> Line_Mark {
	return {points = make([dynamic]Line_Point, context.temp_allocator)}
}


// Forgets the points an edit at `lo` may change the units before
mark_edited :: proc(mark: ^Line_Mark, lo: int) {
	if !mark.set do return

	// An edit before the line may move it
	if lo < mark.start {
		mark.set = false
		return
	}

	if lo < mark.near.at + MARK_GAP do mark.near = {mark.start, 0}
	for len(mark.points) > 0 && lo < mark.points[len(mark.points) - 1].at + MARK_GAP {
		pop(&mark.points)
	}
}


// --- Counting ----------------------------------------------------------------------

// A text read a window at a time into a buffer on the stack (a line of a
// document), or a string held whole
@(private = "file")
Line_Reader :: struct {
	b:      ^buffer.Buffer, // nil for a string
	end:    int,            // nothing at or past it is read
	at:     int,            // where the window starts
	window: []u8,
	space:  [WINDOW]u8,
}

@(private = "file")
WINDOW :: 1024


@(private = "file")
string_reader :: proc(s: string) -> Line_Reader {
	return {end = len(s), window = transmute([]u8)s}
}


// The bytes from `i` (before the end) on that the window holds: four or more,
// or to the end
@(private = "file")
bytes_from :: proc(r: ^Line_Reader, i: int) -> []u8 {
	held := i >= r.at && min(i + 4, r.end) <= r.at + len(r.window)
	if !held && r.b != nil {
		r.at = i
		r.window = buffer.read(r.b, i, min(i + WINDOW, r.end), r.space[:])
	}
	return r.window[i - r.at:]
}


// The units of the characters from a line's `start` that end by `offset`,
// counted on from the mark's nearest point before it; the mark gets the points
// passed and is left near `offset`
@(private = "file")
units_before :: proc(
	r: ^Line_Reader,
	start, offset: int,
	enc: Encoding,
	reading: Reading,
	mark: ^Line_Mark,
) -> int {
	// From the nearest point counted
	from := Line_Point{start, 0}
	if mark != nil {
		if mark.near.at <= offset do from = mark.near
		#reverse for p in mark.points {
			if p.at > offset do continue
			if p.at > from.at do from = p
			break
		}
	}

	i := from.at
	units := from.units
	for i < offset {
		size, n := char_units(bytes_from(r, i), enc, reading)
		if i + size > offset do break

		units += n
		i += size

		// A point an edit at `offset` keeps
		if mark == nil do continue
		if i + MARK_GAP > offset do continue

		mark.near = {i, units}
		last := len(mark.points) > 0 ? mark.points[len(mark.points) - 1].at : start
		if i >= last + MARK_SPACING {
			append(&mark.points, Line_Point{i, units})
		}
	}
	return units
}


// The offset `column` units into the line from `start`, at most its end and
// never inside a character (a column inside one is after it)
@(private = "file")
offset_in :: proc(r: ^Line_Reader, start, column: int, enc: Encoding, reading: Reading) -> int {
	if column <= 0 do return start

	// Raw UTF-8 counts bytes
	if reading == .Raw && enc == .UTF8 {
		_, after := char_around(r, start, min(start + column, r.end))
		return after
	}

	i := start
	units := 0
	for i < r.end && units < column {
		size, n := char_units(bytes_from(r, i), enc, reading)
		units += n
		i += size
	}
	return min(i, r.end)
}


// The valid character `at` is inside, or `at` twice if it is inside none
@(private = "file")
char_around :: proc(r: ^Line_Reader, start, at: int) -> (lead, after: int) {
	if at <= start || at >= r.end || !is_continuation(bytes_from(r, at)[0]) {
		return at, at
	}

	// Back to the byte that may start it
	lead = at - 1
	for lead > max(start, at - 3) && is_continuation(bytes_from(r, lead)[0]) {
		lead -= 1
	}

	size, valid := decode_char(string(bytes_from(r, lead)), 0)
	if valid && lead + size > at {
		return lead, lead + size
	}
	return at, at
}


// The byte length of the character at the start of `text`, and its length in
// the server's units
@(private = "file")
char_units :: proc(text: []u8, enc: Encoding, reading: Reading) -> (size, units: int) {
	if text[0] < 0x80 do return 1, 1

	// clangd's count: as long as its first byte says
	if reading == .Raw && enc == .UTF16 {
		n := lead_size(text[0])
		return n, n == 4 ? 2 : 1
	}

	n, valid := decode_char(string(text), 0)
	switch {
	case !valid && reading == .Raw: return 1, 1
	case !valid:                    return 1, enc == .UTF8 ? 3 : 1
	case enc == .UTF8:              return n, n
	case n == 4:                    return 4, 2
	}
	return n, 1
}


// The byte length a character's first byte says it has (1 for a byte that
// starts none)
@(private = "file")
lead_size :: proc(lead: u8) -> int {
	switch {
	case lead & 0xE0 == 0xC0: return 2
	case lead & 0xF0 == 0xE0: return 3
	case lead & 0xF8 == 0xF0: return 4
	}
	return 1
}


@(private = "file")
is_continuation :: proc(b: u8) -> bool {
	return b & 0xC0 == 0x80
}


// --- Edits to the server -----------------------------------------------------------

// An edit of a document as its server is to get it: [lo, hi) of the text
// replaced by `text`, widened where it makes the bytes beside it into a
// character or out of one, so the server's text stays the document as a
// decoder reads it (deleting "A" from "\xE2A\x82\xAC" leaves "€", which the
// server had as three U+FFFDs). Returns the range of the text before the edit
// and what replaces it (temp)
@(private)
server_edit :: proc(
	b: ^buffer.Buffer,
	lo, hi: int,
	text: string,
) -> (
	from, to: int,
	with: string,
) {
	from, to, with = lo, hi, text

	// The bytes beside the edit, before it and after it: up to three, as a
	// character reaches at most three past its start
	bufs: [6][3]u8
	before_lo := buffer.read(b, lo - 3, lo, bufs[0][:])
	after_lo := buffer.read(b, lo, lo + 3, bufs[1][:])
	before_hi := buffer.read(b, hi - 3, hi, bufs[2][:])
	after_hi := buffer.read(b, hi, hi + 3, bufs[3][:])
	new_after_lo := head(text, after_hi, bufs[4][:])
	new_before_end := tail(before_lo, text, bufs[5][:])

	// Back to the last byte before lo that may start a character (one before
	// it ends by then), if a character is cut at lo before or after the edit
	if !whole_cut(before_lo, after_lo) || !whole_cut(before_lo, new_after_lo) {
		for i := len(before_lo) - 1; i >= 0; i -= 1 {
			if is_continuation(before_lo[i]) do continue

			from = lo - len(before_lo) + i
			break
		}
	}

	// On past the continuation bytes after hi, if a character is cut there
	if !whole_cut(before_hi, after_hi) || !whole_cut(new_before_end, after_hi) {
		for to - hi < len(after_hi) && is_continuation(after_hi[to - hi]) {
			to += 1
		}
	}

	if from == lo && to == hi {
		return
	}

	kept_before := before_lo[len(before_lo) - (lo - from):]
	kept_after := after_hi[:to - hi]
	parts := []string{string(kept_before), text, string(kept_after)}
	with = strings.concatenate(parts, context.temp_allocator)
	return
}


// Whether valid UTF-8 stays valid with [lo, hi) replaced by `text`: the text
// is, and the edit cuts no character
@(private)
keeps_valid :: proc(b: ^buffer.Buffer, lo, hi: int, text: string) -> bool {
	cuts := is_continuation(buffer.byte_at(b, lo)) || is_continuation(buffer.byte_at(b, hi))
	return !cuts && utf8.valid_string(text)
}


// Whether text cut between `before` and `after` (up to three bytes each side)
// cuts no character: each side decodes alone as it does joined
@(private = "file")
whole_cut :: proc(before, after: []u8) -> bool {
	// The last byte before the cut that may start a character: one that
	// starts before it ends by then
	lead := len(before) - 1
	for lead >= 0 && is_continuation(before[lead]) {
		lead -= 1
	}
	if lead < 0 do return true

	joined: [6]u8
	n := copy(joined[:], before[lead:])
	n += copy(joined[n:], after)
	size, valid := decode_char(string(joined[:n]), 0)
	return !valid || lead + size <= len(before)
}


// The first len(out) bytes (or fewer) of `a` then `b`, in `out`
@(private = "file")
head :: proc(a: string, b: []u8, out: []u8) -> []u8 {
	n := copy(out, a)
	n += copy(out[n:], b)
	return out[:n]
}


// The last len(out) bytes (or fewer) of `a` then `b`, in `out`
@(private = "file")
tail :: proc(a: []u8, b: string, out: []u8) -> []u8 {
	from_b := min(len(b), len(out))
	from_a := min(len(a), len(out) - from_b)
	n := copy(out, a[len(a) - from_a:])
	n += copy(out[n:], b[len(b) - from_b:])
	return out[:n]
}


// --- Edits from the server ---------------------------------------------------------

// A server's edit of a document typo sent, [lo, hi) replaced by `text`, as an
// edit of typo's text that keeps the bytes the server had as U+FFFD where the
// edit keeps those: only the part that changes (what the text keeps at either
// end stays as it is), the U+FFFDs of its new text standing for the bytes of
// the part replaced in turn if there are as many. Bytes kept must read as the
// server's text does, not joining into a character: else it keeps less, at
// worst nothing (where the edit brings bytes beside it together into a
// character, the change sent back tells the server). Returns the range
// replaced and its new text (temp)
@(private)
kept_edit :: proc(b: ^buffer.Buffer, lo, hi: int, text: string) -> (from, to: int, with: string) {
	old := string(buffer.read_alloc(b, lo, hi))
	if utf8.valid_string(old) do return lo, hi, text

	// What the text keeps at the start: i bytes of the old text, j of the new
	i := 0
	j := 0
	for i < len(old) && j < len(text) {
		was, size := utf8.decode_rune_in_string(old[i:])
		now, n := utf8.decode_rune_in_string(text[j:])
		if was != now do break

		i += size
		j += n
	}

	// And at the end, back to k and m
	k := len(old)
	m := len(text)
	for k > i && m > j {
		was, size := last_char(old, i, k)
		now, n := utf8.decode_last_rune_in_string(text[j:m])
		if was != now do break

		k -= size
		m -= n
	}

	// Keeping both ends and the bytes in between, both ends, the start, the end
	tries := [?]Kept {
		{i, k, kept_text(old[i:k], text[j:m])},
		{i, k, text[j:m]},
		{i, len(old), text[j:]},
		{0, k, text[:m]},
	}
	for try in tries {
		if reads_as(b, lo, hi, old, try, text) {
			return lo + try.from, lo + try.to, try.with
		}
	}
	return lo, hi, text
}


// old[from:to] replaced by `with`
@(private = "file")
Kept :: struct {
	from, to: int,
	with:     string,
}


// Whether [lo, hi) of the document, its `old` text, with the replacement made
// reads as `text` with the rest read as before: what it holds as `text`, and
// no character made across lo or hi
@(private = "file")
reads_as :: proc(b: ^buffer.Buffer, lo, hi: int, old: string, try: Kept, text: string) -> bool {
	// The bytes beside it too, as many as a character reaches past its start
	bufs: [2][3]u8
	before := string(buffer.read(b, lo - 3, lo, bufs[0][:]))
	after := string(buffer.read(b, hi, hi + 3, bufs[1][:]))
	parts := []string{before, old[:try.from], try.with, old[try.to:], after}
	all := strings.concatenate(parts, context.temp_allocator)
	end := len(all) - len(after)

	// What it holds, a character at a time
	i := len(before)
	for want in text {
		if i >= end do return false

		r, size := utf8.decode_rune_in_string(all[i:end])
		if r != want do return false
		i += size
	}
	if i != end do return false

	// No character from before either end past it
	for s in 0 ..< len(before) {
		size, valid := decode_char(all, s)
		if valid && s + size > len(before) {
			return false
		}
	}
	for s in max(end - 3, 0) ..< end {
		size, valid := decode_char(all, s)
		if valid && s + size > end {
			return false
		}
	}
	return true
}


// The last character of text[from:end] as a decoder going on from `from` reads
// it: a valid character, or its last byte as U+FFFD
@(private = "file")
last_char :: proc(text: string, from, end: int) -> (r: rune, size: int) {
	lead := end - 1
	for lead > max(from, end - 4) && is_continuation(text[lead]) {
		lead -= 1
	}

	r, size = utf8.decode_rune_in_string(text[lead:end])
	if lead + size != end {
		return utf8.RUNE_ERROR, 1
	}
	return
}


// The new text of a changed part, each of its U+FFFDs the old part's next
// bytes a decoder reads as U+FFFD, if there are as many (temp)
@(private = "file")
kept_text :: proc(old, text: string) -> string {
	wanted := strings.count(text, "\uFFFD")
	if wanted == 0 || replaced_count(old) != wanted {
		return text
	}

	sb := strings.builder_make(context.temp_allocator)
	rest := text
	o := 0
	for {
		at := strings.index(rest, "\uFFFD")
		if at < 0 do break

		lo, hi := next_replaced(old, o)
		strings.write_string(&sb, rest[:at])
		strings.write_string(&sb, old[lo:hi])
		rest = rest[at + len("\uFFFD"):]
		o = hi
	}
	strings.write_string(&sb, rest)
	return strings.to_string(sb)
}


// How many characters of `text` a decoder reads as U+FFFD
@(private = "file")
replaced_count :: proc(text: string) -> int {
	n := 0
	for r in text {
		if r == utf8.RUNE_ERROR do n += 1
	}
	return n
}


// The first character of text[from:] that a decoder reads as U+FFFD
@(private = "file")
next_replaced :: proc(text: string, from: int) -> (lo, hi: int) {
	for i := from; i < len(text); {
		r, size := utf8.decode_rune_in_string(text[i:])
		if r == utf8.RUNE_ERROR do return i, i + size

		i += size
	}
	return len(text), len(text)
}


// --- URIs --------------------------------------------------------------------------

// "file:///C:/src/a%20b.odin" for C:\src\a b.odin
uri_from_path :: proc(path: string, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "file://")

	p, _ := strings.replace_all(path, `\`, "/", context.temp_allocator)
	if strings.has_prefix(p, "//") {
		// A UNC path: //server/share/... has the server as the authority
		p = p[2:]
	} else if !strings.has_prefix(p, "/") {
		strings.write_byte(&sb, '/')
	}

	for i in 0 ..< len(p) {
		c := p[i]
		if is_uri_safe(c) {
			strings.write_byte(&sb, c)
		} else {
			hex := "0123456789ABCDEF"
			strings.write_byte(&sb, '%')
			strings.write_byte(&sb, hex[c >> 4])
			strings.write_byte(&sb, hex[c & 15])
		}
	}
	return strings.to_string(sb)
}


// The path of a file URI, in the platform's form (backslashes and an upper-case
// drive letter on Windows)
path_from_uri :: proc(uri: string, allocator := context.allocator) -> (path: string, ok: bool) {
	PREFIX :: "file://"
	if len(uri) < len(PREFIX) || !strings.equal_fold(uri[:len(PREFIX)], PREFIX) {
		return "", false
	}
	rest := uri[len(PREFIX):]

	// Decode the escapes
	sb := strings.builder_make(context.temp_allocator)
	if !strings.has_prefix(rest, "/") {
		strings.write_string(&sb, "//") // a server name: a UNC path
	}
	for i := 0; i < len(rest); i += 1 {
		c := rest[i]
		hi, lo: u8
		hex_ok := false
		if c == '%' && i + 2 < len(rest) {
			hi, lo = hex_value(rest[i + 1]), hex_value(rest[i + 2])
			hex_ok = hi < 16 && lo < 16
		}
		if hex_ok {
			strings.write_byte(&sb, hi << 4 | lo)
			i += 2
		} else {
			strings.write_byte(&sb, c)
		}
	}
	decoded := strings.to_string(sb)

	when ODIN_OS == .Windows {
		// "/c:/src" is C:\src
		bytes := transmute([]u8)decoded
		has_drive := len(bytes) >= 3 && bytes[0] == '/' && bytes[2] == ':'
		if has_drive {
			bytes = bytes[1:]
			if bytes[0] >= 'a' && bytes[0] <= 'z' {
				bytes[0] -= 'a' - 'A'
			}
		}
		native, allocated := strings.replace_all(string(bytes), "/", `\`, allocator)
		if !allocated do native = strings.clone(native, allocator)
		return native, true
	} else {
		return strings.clone(decoded, allocator), true
	}
}


@(private = "file")
is_uri_safe :: proc(c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		return true
	case '-', '.', '_', '~', '/', ':':
		return true
	}
	return false
}


// 0-15, or 255 for a byte that isn't a hex digit
@(private = "file")
hex_value :: proc(c: u8) -> u8 {
	switch c {
	case '0' ..= '9': return c - '0'
	case 'a' ..= 'f': return c - 'a' + 10
	case 'A' ..= 'F': return c - 'A' + 10
	}
	return 255
}
