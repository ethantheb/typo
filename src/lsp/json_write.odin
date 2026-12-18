package lsp

// Writing values as JSON for servers. Strings go as the UTF-8 they are,
// escaping only what JSON must; each byte that starts no valid character goes
// as U+FFFD, as a decoder reads it, so a document that isn't valid UTF-8 (a
// Latin-1 file) still makes valid JSON (core:encoding/json writes such a byte
// as "\xNN", which no server reads). Positions count that byte as the U+FFFD
// the server has (position.odin). Strings, structs, lists, maps and unions are
// written here as core:encoding/json writes them (field names, tags, omitempty,
// map keys); numbers, booleans and runes by core:encoding/json

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"


// `v` as JSON, from the temp allocator; "null" for a value JSON can't hold
to_json :: proc(v: any) -> string {
	sb := strings.builder_make(context.temp_allocator)
	if !write_json(&sb, v) do return "null"
	return strings.to_string(sb)
}


// Writes `v` as JSON; false if some part of it can't be
write_json :: proc(sb: ^strings.Builder, v: any) -> bool {
	if v == nil {
		strings.write_string(sb, "null")
		return true
	}

	ti := runtime.type_info_base(type_info_of(v.id))
	#partial switch info in ti.variant {
	case runtime.Type_Info_String:
		s, is_string := reflect.as_string(v)
		if !is_string do return false
		write_json_string(sb, s)
		return true

	case runtime.Type_Info_Struct:
		strings.write_byte(sb, '{')
		first := true
		ok := write_fields(sb, v, &first)
		strings.write_byte(sb, '}')
		return ok

	case runtime.Type_Info_Array,
	     runtime.Type_Info_Slice,
	     runtime.Type_Info_Dynamic_Array,
	     runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		return write_list(sb, v)

	case runtime.Type_Info_Enumerated_Array:
		return write_enum_array(sb, v, info)

	case runtime.Type_Info_Map:
		return write_map(sb, v)

	case runtime.Type_Info_Union:
		return write_json(sb, reflect.get_union_variant(v))

	case runtime.Type_Info_Pointer:
		// Only JSON's null is a pointer
		if v.id != typeid_of(json.Null) do return false
		strings.write_string(sb, "null")
		return true

	case runtime.Type_Info_Any:
		return false
	}

	// Numbers, booleans, enums, bit sets (and what core refuses too)
	opt: json.Marshal_Options
	return json.marshal_to_builder(sb, v, &opt) == nil
}


// `s` as a JSON string: UTF-8 as it is, escaping quotes, backslashes and
// control characters; a byte that starts no valid character as U+FFFD
write_json_string :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')

	// Runs of bytes that need no escape are written whole
	run := 0
	for i := 0; i < len(s); {
		c := s[i]
		plain := c >= 0x20 && c != '"' && c != '\\'
		if plain && c < 0x80 {
			i += 1
			continue
		}

		size, valid := decode_char(s, i)
		if plain && valid {
			i += size
			continue
		}

		strings.write_string(sb, s[run:i])
		write_escape(sb, c)
		i += 1
		run = i
	}
	strings.write_string(sb, s[run:])

	strings.write_byte(sb, '"')
}


// The byte length of the character at text[i], and whether it is one: a byte
// that starts no valid UTF-8 character (a Latin-1 letter, a lone continuation
// byte, an encoded surrogate) is one byte, read as U+FFFD
@(private)
decode_char :: proc(text: string, i: int) -> (size: int, valid: bool) {
	if text[i] < 0x80 do return 1, true

	r, n := utf8.decode_rune_in_string(text[i:])
	if r == utf8.RUNE_ERROR && n <= 1 {
		return 1, false
	}
	return n, true
}


// A byte of a string that JSON escapes: a quote, a backslash or a control
// character; a byte that starts no character as U+FFFD
@(private = "file")
write_escape :: proc(sb: ^strings.Builder, c: u8) {
	HEX := "0123456789abcdef"

	switch c {
	case '"':  strings.write_string(sb, `\"`)
	case '\\': strings.write_string(sb, `\\`)
	case '\n': strings.write_string(sb, `\n`)
	case '\r': strings.write_string(sb, `\r`)
	case '\t': strings.write_string(sb, `\t`)
	case '\b': strings.write_string(sb, `\b`)
	case '\f': strings.write_string(sb, `\f`)
	case:
		if c >= 0x80 {
			strings.write_string(sb, "\uFFFD")
			return
		}
		strings.write_string(sb, `\u00`)
		strings.write_byte(sb, HEX[c >> 4])
		strings.write_byte(sb, HEX[c & 15])
	}
}


// A struct's fields as members, named by their `json` tags as
// core:encoding/json names them; `using _: T` fields' members in their place
@(private = "file")
write_fields :: proc(sb: ^strings.Builder, v: any, first: ^bool) -> bool {
	info := runtime.type_info_base(type_info_of(v.id)).variant.(runtime.Type_Info_Struct)

	for name, i in info.names[:info.field_count] {
		// "key,flags"
		tag := reflect.struct_tag_get(reflect.Struct_Tag(info.tags[i]), "json")
		comma := strings.index_byte(tag, ',')
		key := comma >= 0 ? tag[:comma] : tag
		flags := comma >= 0 ? tag[comma + 1:] : ""
		if key == "-" do continue

		// Left out when empty, if its tag says omitempty
		omit_empty := false
		for flag in strings.split_iterator(&flags, ",") {
			if flag == "omitempty" do omit_empty = true
		}
		field := any{rawptr(uintptr(v.data) + info.offsets[i]), info.types[i].id}
		if omit_empty && is_empty(field) {
			continue
		}

		// Embedded: its members go in this object
		if key == "" && info.usings[i] && name == "_" {
			if !write_fields(sb, field, first) do return false
			continue
		}

		if !first^ do strings.write_byte(sb, ',')
		first^ = false
		write_json_string(sb, key != "" ? key : name)
		strings.write_byte(sb, ':')
		if !write_json(sb, field) do return false
	}
	return true
}


// Whether an omitempty field is left out, as core:encoding/json decides: an
// empty string, slice, dynamic array or map; a nil any, typeid, pointer,
// multi-pointer, procedure, union, empty bit set or SOA pointer. Numbers,
// booleans, enums, structs and fixed arrays are always written
@(private = "file")
is_empty :: proc(v: any) -> bool {
	if v == nil do return true

	ti := runtime.type_info_core(type_info_of(v.id))
	#partial switch info in ti.variant {
	case runtime.Type_Info_String:
		switch x in v {
		case string:    return x == ""
		case cstring:   return x == nil || x == ""
		case string16:  return x == ""
		case cstring16: return x == nil || x == ""
		}
	case runtime.Type_Info_Any:
		return v.(any) == nil
	case runtime.Type_Info_Type_Id:
		return v.(typeid) == nil
	case runtime.Type_Info_Pointer, runtime.Type_Info_Multi_Pointer, runtime.Type_Info_Procedure:
		return (^rawptr)(v.data)^ == nil
	case runtime.Type_Info_Dynamic_Array:
		return (^runtime.Raw_Dynamic_Array)(v.data).len == 0
	case runtime.Type_Info_Slice:
		return (^runtime.Raw_Slice)(v.data).len == 0
	case runtime.Type_Info_Union, runtime.Type_Info_Bit_Set, runtime.Type_Info_Soa_Pointer:
		return reflect.is_nil(v)
	case runtime.Type_Info_Map:
		return (^runtime.Raw_Map)(v.data).len == 0
	}
	return false
}


@(private = "file")
write_list :: proc(sb: ^strings.Builder, v: any) -> bool {
	strings.write_byte(sb, '[')
	it := 0
	for elem, i in reflect.iterate_array(v, &it) {
		if i > 0 do strings.write_byte(sb, ',')
		if !write_json(sb, elem) do return false
	}
	strings.write_byte(sb, ']')
	return true
}


// A map as an object, its keys strings or integers (written in decimal)
@(private = "file")
write_map :: proc(sb: ^strings.Builder, v: any) -> bool {
	strings.write_byte(sb, '{')
	it := 0
	first := true
	for key, value in reflect.iterate_map(v, &it) {
		name, has_name := key_name(key)
		if !has_name do return false

		if !first do strings.write_byte(sb, ',')
		first = false
		write_json_string(sb, name)
		strings.write_byte(sb, ':')
		if !write_json(sb, value) do return false
	}
	strings.write_byte(sb, '}')
	return true
}


// A map key as a member's name: a string, or an integer in decimal (temp)
@(private = "file")
key_name :: proc(key: any) -> (name: string, ok: bool) {
	ti := runtime.type_info_base(type_info_of(key.id))
	#partial switch info in ti.variant {
	case runtime.Type_Info_String:
		return reflect.as_string(key)
	case runtime.Type_Info_Integer:
		if info.signed {
			n := reflect.as_i64(key) or_return
			return fmt.tprint(n), true
		}
		n := reflect.as_u64(key) or_return
		return fmt.tprint(n), true
	}
	return "", false
}


// An enumerated array as an object keyed by its enum's names, as
// core:encoding/json writes one
@(private = "file")
write_enum_array :: proc(
	sb: ^strings.Builder,
	v: any,
	info: runtime.Type_Info_Enumerated_Array,
) -> bool {
	index := runtime.type_info_base(info.index).variant.(runtime.Type_Info_Enum)

	strings.write_byte(sb, '{')
	first := true
	for i in 0 ..< info.count {
		value := info.min_value + runtime.Type_Info_Enum_Value(i)
		at, named := slice.linear_search(index.values, value)
		if !named do continue

		if !first do strings.write_byte(sb, ',')
		first = false
		write_json_string(sb, index.names[at])
		strings.write_byte(sb, ':')
		elem := any{rawptr(uintptr(v.data) + uintptr(i * info.elem_size)), info.elem.id}
		if !write_json(sb, elem) do return false
	}
	strings.write_byte(sb, '}')
	return true
}
