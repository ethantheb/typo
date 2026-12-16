package plugins

// Lua values to JSON and back: call arguments and results cross between the
// threads as JSON, and plugins get typo.json. A table with a first element is
// an array (its elements 1..#t), as is an empty one typo.json.array marked (and
// an empty array decoded); any other is an object. JSON null is nil.
// Encoding never allocates in Lua, so it can't raise; decoding refuses text
// nested past JSON_DECODE_DEPTH (the parser recurses), or whose parse would
// take more than the plugin's state has left, before parsing

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import lua "../../vendor/luajit"


// The deepest value encoded (a table holding itself stops here)
@(private = "file")
JSON_MAX_DEPTH :: 64

// The deepest text decoded
@(private = "file")
JSON_DECODE_DEPTH :: 200

// What decoding takes of the host's memory, about: for each value (the
// parser's value, its place in an array or map and their growth) and for each
// byte of text (strings unquoted)
@(private = "file")
DECODE_VALUE_COST :: 160
@(private = "file")
DECODE_BYTE_COST :: 2


@(private = "file")
Encoder :: struct {
	L:     ^lua.State,
	sb:    strings.Builder,
	limit: int, // the most bytes
}


// The value at `idx` as JSON text of at most `limit` bytes (with
// `allocator`), or why it can't be
@(private)
json_encode :: proc(
	L: ^lua.State,
	idx: c.int,
	allocator := context.allocator,
	limit := max(int),
) -> (
	text: string,
	problem: string,
) {
	e := Encoder{L = L, sb = strings.builder_make(allocator), limit = limit}
	problem = encode_value(&e, absolute(L, idx), 0)
	if problem == "" && strings.builder_len(e.sb) > limit {
		problem = too_big(&e)
	}
	if problem != "" {
		strings.builder_destroy(&e.sb)
		return "", problem
	}
	return strings.to_string(e.sb), ""
}


// Why json_push pushed nothing
@(private)
JSON_INVALID :: "not valid JSON (or nested too deep)"
@(private)
JSON_TOO_LARGE :: "not enough memory to decode the JSON"


// Pushes JSON text as a Lua value, or says why not (nothing pushed): it isn't
// JSON, is nested too deep, or its parse would take more than the plugin's
// state has left. The parser's values are let go once pushed
@(private)
json_push :: proc(L: ^lua.State, text: string) -> (ok: bool, problem: string) {
	values, too_deep := json_scan(text, JSON_DECODE_DEPTH)
	if too_deep do return false, JSON_INVALID

	// The parser's memory isn't the state's, so it is held to what the state
	// may still take, once what it holds that is garbage is collected (a
	// callback that ran out of memory leaves it full)
	cost := values * DECODE_VALUE_COST + len(text) * DECODE_BYTE_COST
	if cost > state_room() {
		lua.gc(L, .COLLECT, 0)
		if cost > state_room() do return false, JSON_TOO_LARGE
	}

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	value, err := json.parse_string(
		text,
		spec = .JSON,
		parse_integers = true,
		allocator = context.temp_allocator,
	)
	if err != nil do return false, JSON_INVALID

	push_value(L, value)
	return true, ""
}


// `s` as a JSON string (temp)
@(private)
json_quote :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	write_quoted(&sb, s)
	return strings.to_string(sb)
}


// --- Encoding ----------------------------------------------------------------------

// Writes a value, or says why not. The limit is checked before each value and
// each string, so the text never grows far past it
@(private = "file")
encode_value :: proc(e: ^Encoder, idx: c.int, depth: int) -> string {
	if depth > JSON_MAX_DEPTH do return "a value nested too deep for JSON"
	if strings.builder_len(e.sb) > e.limit do return too_big(e)

	L := e.L
	#partial switch lua.type(L, idx) {
	case .NIL, .NONE:
		strings.write_string(&e.sb, "null")
	case .BOOLEAN:
		strings.write_string(&e.sb, lua.toboolean(L, idx) ? "true" : "false")
	case .NUMBER:
		write_number(&e.sb, f64(lua.tonumber(L, idx)))
	case .STRING:
		return encode_string(e, lua_string(L, idx))
	case .TABLE:
		return encode_table(e, idx, depth)
	case:
		return "functions and other Lua values can't be JSON"
	}
	return ""
}


// A string, unless it takes the text past its limit
@(private = "file")
encode_string :: proc(e: ^Encoder, s: string) -> string {
	if strings.builder_len(e.sb) + len(s) > e.limit do return too_big(e)

	write_quoted(&e.sb, s)
	if strings.builder_len(e.sb) > e.limit do return too_big(e)
	return ""
}


@(private = "file")
too_big :: proc(e: ^Encoder) -> string {
	return fmt.tprintf("a value over %d KB as JSON", e.limit / 1024)
}


@(private = "file")
encode_table :: proc(e: ^Encoder, idx: c.int, depth: int) -> string {
	L := e.L
	if lua.checkstack(L, 4) == 0 do return "out of memory"

	// An array: its elements 1..#t
	n := int(lua.objlen(L, idx))
	if n > 0 {
		strings.write_byte(&e.sb, '[')
		for i in 1 ..= n {
			if i > 1 do strings.write_byte(&e.sb, ',')
			lua.rawgeti(L, idx, c.int(i))
			problem := encode_value(e, lua.gettop(L), depth + 1)
			lua.pop(L, 1)
			if problem != "" do return problem
		}
		strings.write_byte(&e.sb, ']')
		return ""
	}
	if marked_array(L, idx) {
		strings.write_string(&e.sb, "[]")
		return ""
	}

	// An object, its keys as strings
	strings.write_byte(&e.sb, '{')
	first := true
	lua.pushnil(L)
	for lua.next(L, idx) != 0 {
		if !first do strings.write_byte(&e.sb, ',')
		first = false

		problem := encode_key(e, -2)
		if problem == "" {
			strings.write_byte(&e.sb, ':')
			problem = encode_value(e, lua.gettop(L), depth + 1)
		}
		lua.pop(L, 1)
		if problem != "" {
			lua.pop(L, 1)
			return problem
		}
	}
	strings.write_byte(&e.sb, '}')
	return ""
}


// Whether a table has typo.json.array's metatable. Nothing here allocates
@(private = "file")
marked_array :: proc(L: ^lua.State, idx: c.int) -> bool {
	if lua.getmetatable(L, idx) == 0 do return false

	lua.pushlightuserdata(L, &array_tag)
	lua.rawget(L, lua.REGISTRYINDEX)
	marked := lua.rawequal(L, -1, -2)
	lua.pop(L, 2)
	return bool(marked)
}


// A key as a JSON string. A number is written here, as tolstring would turn
// it into a string in place (which confuses next, and allocates)
@(private = "file")
encode_key :: proc(e: ^Encoder, idx: c.int) -> string {
	#partial switch lua.type(e.L, idx) {
	case .STRING:
		return encode_string(e, lua_string(e.L, idx))
	case .NUMBER:
		strings.write_byte(&e.sb, '"')
		write_number(&e.sb, f64(lua.tonumber(e.L, idx)))
		strings.write_byte(&e.sb, '"')
	case:
		return "a table key that isn't a string or a number can't be JSON"
	}
	return ""
}


// A whole number without a fraction; infinities and NaN (which JSON lacks) as null
@(private = "file")
write_number :: proc(sb: ^strings.Builder, n: f64) {
	if math.is_nan(n) || math.is_inf(n) {
		strings.write_string(sb, "null")
		return
	}
	if n == math.trunc(n) && abs(n) < 1e15 {
		strings.write_i64(sb, i64(n))
		return
	}

	// strconv signs a positive number too, which JSON doesn't allow
	buf: [64]u8
	text := strconv.write_float(buf[:], n, 'g', -1, 64)
	strings.write_string(sb, strings.trim_prefix(text, "+"))
}


// `s` as a JSON string. JSON is UTF-8: a byte that isn't (a Lua string holds
// any bytes) becomes U+FFFD rather than invalid JSON
@(private = "file")
write_quoted :: proc(sb: ^strings.Builder, s: string) {
	HEX := "0123456789abcdef"

	strings.write_byte(sb, '"')
	for i := 0; i < len(s); {
		b := s[i]
		switch b {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			switch {
			case b < 0x20:
				strings.write_string(sb, `\u00`)
				strings.write_byte(sb, HEX[b >> 4])
				strings.write_byte(sb, HEX[b & 15])
			case b < 0x80:
				strings.write_byte(sb, b)
			case:
				// A character, or a byte that isn't one
				r, size := utf8.decode_rune(s[i:])
				if r == utf8.RUNE_ERROR && size <= 1 {
					strings.write_rune(sb, utf8.RUNE_ERROR)
				} else {
					strings.write_string(sb, s[i:][:size])
				}
				i += max(size, 1)
				continue
			}
		}
		i += 1
	}
	strings.write_byte(sb, '"')
}


// --- Decoding ----------------------------------------------------------------------

// About how many values JSON text holds (arrays, objects and what commas
// part), and whether it nests them deeper than `most`, strings skipped; a
// scan, not a parse
json_scan :: proc(text: string, most: int) -> (values: int, too_deep: bool) {
	depth := 0
	in_string := false
	escaped := false
	values = 1

	for i in 0 ..< len(text) {
		b := text[i]
		if in_string {
			switch {
			case escaped:  escaped = false
			case b == '\\': escaped = true
			case b == '"':  in_string = false
			}
			continue
		}

		switch b {
		case '"':
			in_string = true
		case ',':
			values += 1
		case '[', '{':
			values += 1
			depth += 1
			if depth > most do return values, true
		case ']', '}':
			depth -= 1
		}
	}
	return values, false
}


@(private = "file")
push_value :: proc(L: ^lua.State, value: json.Value) {
	lua.L_checkstack(L, 3, "JSON nested too deep")

	switch v in value {
	case json.Null:
		lua.pushnil(L)
	case json.Integer:
		lua.pushnumber(L, lua.Number(v))
	case json.Float:
		lua.pushnumber(L, lua.Number(v))
	case json.Boolean:
		lua.pushboolean(L, b32(v))
	case json.String:
		push_string(L, v)
	case json.Array:
		lua.createtable(L, c.int(len(v)), 0)
		for item, i in v {
			push_value(L, item)
			lua.rawseti(L, -2, c.int(i + 1))
		}

		// An empty one stays an array when encoded again
		if len(v) == 0 {
			lua.pushlightuserdata(L, &array_tag)
			lua.rawget(L, lua.REGISTRYINDEX)
			if lua.type(L, -1) == .TABLE {
				lua.setmetatable(L, -2)
			} else {
				lua.pop(L, 1)
			}
		}
	case json.Object:
		lua.createtable(L, 0, c.int(len(v)))
		for key, item in v {
			push_string(L, key)
			push_value(L, item)
			lua.rawset(L, -3)
		}
	}
}


// A stack index that stays put as values are pushed
@(private)
absolute :: proc(L: ^lua.State, idx: c.int) -> c.int {
	if idx > 0 || idx <= lua.REGISTRYINDEX {
		return idx
	}
	return lua.gettop(L) + idx + 1
}
