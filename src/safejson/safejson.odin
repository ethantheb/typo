package safejson

import "core:encoding/json"
import "core:mem"
import "core:reflect"
import "core:strings"
import "core:unicode/utf8"

// Reading JSON that came from outside (a repository's session, a language
// server, herdr-core, `typo ctl`, a plugin). core:encoding/json goes down a
// call per array or object, so text nested deep enough overflows the thread's
// stack, which ends typo. Here the text is scanned first, without recursing
// or making anything, and refused past a depth.
//
// Text is read as plain JSON, never JSON5 (core's default): its comments, which
// core's tokenizer also recurses over, and its other quotes would let text
// hide from the scan. A caller of core's parser that only scans here passes
// .JSON too


// How deep arrays and objects may go. A level takes core's parser about 3 KB
// of stack in a debug build, of the 1 MB a thread has on Windows
MAX_DEPTH :: 128

Problem :: enum {
	None,
	Too_Deep,
	Invalid,
}

// What JSON text holds. The counts are upper bounds: an empty array or object
// counts a value inside it
Shape :: struct {
	depth:   int, // how deep arrays and objects go
	objects: int,
	keys:    int,
	values:  int, // arrays and objects too
}


// What the text holds, giving up (true) once it nests past `most`. Never
// counts less than core's parser would find, whatever the text: a string
// ends at a line break, as it does there, though that isn't valid JSON
scan :: proc(text: string, most := MAX_DEPTH) -> (s: Shape, too_deep: bool) #no_bounds_check {
	depth := 0
	s.values = 1

	for i := 0; i < len(text); i += 1 {
		switch text[i] {
		case '"':
			i = string_end(text, i)
		case ',':
			s.values += 1
		case ':':
			s.keys += 1
		case '{', '[':
			if text[i] == '{' do s.objects += 1
			s.values += 1
			depth += 1
			s.depth = max(s.depth, depth)
			if depth > most do return s, true
		case '}', ']':
			depth -= 1
		}
	}
	return s, false
}


// The text with U+FFFD for each byte that starts no UTF-8 character, as a
// decoder reads it: core's parser refuses the whole text for one, though a
// server quoting a Latin-1 file may send it. The text itself when it has none
decoded :: proc(text: string, allocator := context.temp_allocator) -> string {
	if utf8.valid_string(text) do return text

	sb := strings.builder_make(0, len(text) + 16, allocator)
	for i := 0; i < len(text); {
		r, size := utf8.decode_rune_in_string(text[i:])
		strings.write_rune(&sb, r)
		i += max(size, 1)
	}
	return strings.to_string(sb)
}


// Parses text, unless it nests past MAX_DEPTH
parse :: proc(
	text: string,
	allocator := context.temp_allocator,
) -> (
	value: json.Value,
	problem: Problem,
) {
	_, too_deep := scan(text)
	if too_deep do return nil, .Too_Deep

	// The values are copies, so the decoded text needn't last as long as they do
	plain := decoded(text)
	v, err := json.parse_string(plain, .JSON, parse_integers = true, allocator = allocator)
	if err != nil do return nil, .Invalid
	return v, .None
}


// A number written as a float (1.0, 2e3) as a whole one; false for one past
// what an int holds (1e999 reads as infinity), whose cast could be anything
whole :: proc(f: json.Float) -> (n: int, ok: bool) {
	LIMIT :: 1 << 53
	fits := f >= -LIMIT && f <= LIMIT
	return fits ? int(f) : 0, fits
}


// Reads text into a struct, unless it nests past MAX_DEPTH. What a failed read
// made stays in `allocator`, which should be an arena
unmarshal :: proc(text: string, out: ^$T, allocator := context.temp_allocator) -> Problem {
	_, too_deep := scan(text)
	if too_deep do return .Too_Deep

	err := json.unmarshal_string(text, out, .JSON, allocator)
	return err == nil ? .None : .Invalid
}


// Reads an object into a struct a field at a time, so one of another type (a
// newer typo's) doesn't lose the others: a field that can't be read keeps the
// value it had and is named in `unread` (temp). Fields the struct doesn't have
// are passed over. False if the text isn't an object, or nests past MAX_DEPTH
unmarshal_fields :: proc(
	text: string,
	out: ^$T,
	allocator := context.temp_allocator,
) -> (
	unread: []string,
	ok: bool,
) {
	_, too_deep := scan(text)
	if too_deep do return nil, false
	if !json.is_valid(transmute([]u8)text, .JSON) do return nil, false

	it := items(text)
	if !it.object do return nil, false

	names := make([dynamic]string, context.temp_allocator)
	for key, value in next(&it) {
		field, known := field_named(T, key)
		if !known do continue

		// An object with this field alone, so a failure leaves the others
		parts := [?]string{`{"`, key, `":`, value, `}`}
		alone := strings.concatenate(parts[:], context.temp_allocator)
		one: T
		if json.unmarshal_string(alone, &one, .JSON, allocator) != nil {
			append(&names, key)
			continue
		}

		from := rawptr(uintptr(&one) + field.offset)
		to := rawptr(uintptr(out) + field.offset)
		mem.copy(to, from, field.type.size)
	}
	return names[:], true
}


// Whether a struct has a field of this name in JSON
has_field :: proc($T: typeid, key: string) -> bool {
	_, known := field_named(T, key)
	return known
}


@(private = "file")
field_named :: proc(T: typeid, key: string) -> (field: reflect.Struct_Field, known: bool) {
	for i in 0 ..< reflect.struct_field_count(T) {
		f := reflect.struct_field_at(T, i)
		name, _, _ := strings.partition(reflect.struct_tag_get(f.tag, "json"), ",")
		if name == "" do name = f.name
		if name == key do return f, true
	}
	return
}


// --- A level at a time -------------------------------------------------------------

// The members of an object, or the elements of an array, each value as its
// text (a slice of the whole). Works on text nested any deep, as it never goes
// down a level; in text that isn't valid JSON it stops, or gives what is there
Items :: struct {
	text:   string,
	at:     int,
	object: bool,
}


items :: proc(text: string) -> (it: Items) {
	it.text = text
	it.at = skip_space(text, 0)
	if it.at >= len(text) do return

	switch text[it.at] {
	case '{': it.object = true
	case '[':
	case:
		it.at = len(text)
		return
	}
	it.at += 1
	return
}


// The next one: its key as written, without its quotes ("" in an array), and
// its value
next :: proc(it: ^Items) -> (key, value: string, ok: bool) {
	text := it.text
	i := skip_space(text, it.at)

	if it.object {
		if i >= len(text) || text[i] != '"' {
			return
		}
		end := string_end(text, i)
		if end >= len(text) do return

		key = text[i + 1:end]
		i = skip_space(text, end + 1)
		if i >= len(text) || text[i] != ':' {
			return
		}
		i = skip_space(text, i + 1)
	}

	end := value_end(text, i)
	value = strings.trim_right_space(text[i:end])
	if value == "" do return

	it.at = end
	if end < len(text) && text[end] == ',' {
		it.at = end + 1
	}
	return key, value, true
}


// The value of an object's member, as its text
member :: proc(text, key: string) -> (value: string, found: bool) {
	it := items(text)
	if !it.object do return

	for k, v in next(&it) {
		if k == key do return v, true
	}
	return
}


// Where the value starting at `start` ends: at the comma or bracket after it
@(private = "file")
value_end :: proc(text: string, start: int) -> int {
	depth := 0
	for i := start; i < len(text); i += 1 {
		switch text[i] {
		case '"':
			i = string_end(text, i)
		case '{', '[':
			depth += 1
		case '}', ']':
			if depth == 0 do return i
			depth -= 1
		case ',':
			if depth == 0 do return i
		}
	}
	return len(text)
}


// Where the string opened by the quote at `start` ends: its closing quote, a
// line break, where core's tokenizer ends it too, or the text's end
@(private = "file")
string_end :: proc(text: string, start: int) -> int #no_bounds_check {
	i := start + 1
	for i < len(text) {
		switch text[i] {
		case '"', '\n': return i
		case '\\':      i += 1
		}
		i += 1
	}
	return len(text)
}


@(private = "file")
skip_space :: proc(text: string, start: int) -> int {
	for i in start ..< len(text) {
		switch text[i] {
		case ' ', '\t', '\r', '\n':
		case:
			return i
		}
	}
	return len(text)
}
