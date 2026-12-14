package toml

// TOML values to JSON text and back, for tables whose content typo keeps
// without knowing it: a language server's `settings` (langs/config.odin) and a
// plugin's [plugins.<name>] table (settings.odin), written back as they were read

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"


// A TOML value as JSON text (owned; keys of tables sorted). JSON has no inf or
// nan: they go as null, so a table written back leaves them out
to_json :: proc(value: Value, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	write_json(&sb, value)
	return strings.to_string(sb)
}


// JSON text as a TOML inline value (temp). Null values are left out, in tables
// and lists; text that isn't JSON is an empty string
from_json :: proc(text: string) -> string {
	value, err := json.parse_string(text, parse_integers = true, allocator = context.temp_allocator)
	if err != nil do value = nil

	sb := strings.builder_make(context.temp_allocator)
	write_toml(&sb, value)
	return strings.to_string(sb)
}


// A bare key if it can be one, else quoted (temp)
key :: proc(k: string) -> string {
	bare := k != ""
	for i in 0 ..< len(k) {
		if !is_bare_key_char(k[i]) do bare = false
	}
	return bare ? k : quote(k)
}


@(private = "file")
write_json :: proc(sb: ^strings.Builder, value: Value) {
	switch v in value {
	case string: json_quote(sb, v)
	case i64:    fmt.sbprintf(sb, "%d", v)
	case f64:
		// JSON has no inf or nan: left out as null
		if math.is_nan(v) || math.is_inf(v) {
			strings.write_string(sb, "null")
		} else {
			write_float(sb, v)
		}
	case bool:   fmt.sbprintf(sb, "%v", v)
	case []Value:
		strings.write_byte(sb, '[')
		for item, i in v {
			if i > 0 do strings.write_byte(sb, ',')
			write_json(sb, item)
		}
		strings.write_byte(sb, ']')
	case ^Table:
		keys := make([dynamic]string, context.temp_allocator)
		for k in v do append(&keys, k)
		slice.sort(keys[:])

		strings.write_byte(sb, '{')
		for k, i in keys {
			if i > 0 do strings.write_byte(sb, ',')
			json_quote(sb, k)
			strings.write_byte(sb, ':')
			write_json(sb, v[k])
		}
		strings.write_byte(sb, '}')
	}
}


// A finite float as JSON and TOML both read it, a float again: 1.0 keeps its
// ".0", as 1 would read back as an integer
@(private = "file")
write_float :: proc(sb: ^strings.Builder, v: f64) {
	buf: [64]u8
	text := strings.trim_prefix(strconv.write_float(buf[:], v, 'g', -1, 64), "+")
	strings.write_string(sb, text)
	if !strings.contains_any(text, ".eEn") {
		strings.write_string(sb, ".0")
	}
}


// `s` as a JSON string
@(private = "file")
json_quote :: proc(sb: ^strings.Builder, s: string) {
	HEX := "0123456789abcdef"

	strings.write_byte(sb, '"')
	for i in 0 ..< len(s) {
		b := s[i]
		switch b {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			if b < 0x20 {
				strings.write_string(sb, `\u00`)
				strings.write_byte(sb, HEX[b >> 4])
				strings.write_byte(sb, HEX[b & 15])
			} else {
				strings.write_byte(sb, b)
			}
		}
	}
	strings.write_byte(sb, '"')
}


@(private = "file")
write_toml :: proc(sb: ^strings.Builder, value: json.Value) {
	#partial switch v in value {
	case json.String:  strings.write_string(sb, quote(v))
	case json.Integer: fmt.sbprintf(sb, "%d", v)
	case json.Float:   write_float(sb, v)
	case json.Boolean: fmt.sbprintf(sb, "%v", v)
	case json.Array:
		strings.write_byte(sb, '[')
		written := 0
		for item in v {
			if is_null(item) do continue

			if written > 0 do strings.write_string(sb, ", ")
			write_toml(sb, item)
			written += 1
		}
		strings.write_byte(sb, ']')
	case json.Object:
		keys := make([dynamic]string, context.temp_allocator)
		for k, item in v {
			if !is_null(item) do append(&keys, k)
		}
		slice.sort(keys[:])

		strings.write_string(sb, "{")
		for k, i in keys {
			strings.write_string(sb, i > 0 ? ", " : " ")
			fmt.sbprintf(sb, "%s = ", key(k))
			write_toml(sb, v[k])
		}
		strings.write_string(sb, len(keys) > 0 ? " }" : "}")
	case:
		strings.write_string(sb, `""`)
	}
}


// A JSON null, which TOML has no value for
@(private = "file")
is_null :: proc(v: json.Value) -> bool {
	_, null := v.(json.Null)
	return v == nil || null
}
