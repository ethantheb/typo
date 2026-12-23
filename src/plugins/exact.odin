package plugins

// JSON as it was written: the members of an object or the elements of an
// array, each as its own text, for a plugin that shows a message exactly as
// it came. Decoding loses what Lua has no value for (a null, a number's last
// digits, a name given twice), and encoding again writes it another way

import "base:runtime"
import "core:c"
import "core:strings"
import "core:unicode/utf8"

import lua "../../vendor/luajit"
import "../safejson"


// The most members json.members lists
@(private = "file")
MEMBERS_MAX :: 10_000


// typo._json_members(text, key...) -> what the object or array in `text` holds,
// or the one the keys lead to, in its order: a list of {name, json, text}.
// `json` is the value as it is written; `text` is there for a string that says
// all its characters (string_said). Nothing when there is no object or array
// there, one of the keys is there twice, or it holds more than MEMBERS_MAX
@(private)
fn_json_members :: proc "c" (L: ^lua.State) -> c.int {
	context = runtime.default_context()
	count := lua.gettop(L)
	for i in 1 ..= max(count, 1) {
		if lua.type(L, i) != .STRING do return raise(L, "json.members takes strings")
	}

	text := lua_string(L, 1)
	for i in 2 ..= count {
		value, only := only_member(text, lua_string(L, i))
		if !only do return 0
		text = value
	}
	return push_members(L, text) ? 1 : 0
}


// The value of a member an object has once
@(private = "file")
only_member :: proc(text, key: string) -> (value: string, only: bool) {
	it := safejson.items(text)
	if !it.object do return "", false

	found := 0
	for name, v in safejson.next(&it) {
		// A name with an escape may be this one written another way
		if strings.index_byte(name, '\\') >= 0 do return "", false
		if name == key {
			value = v
			found += 1
		}
	}
	return value, found == 1 && all_read(&it)
}


// Whether the items went on to the end of the object or array
@(private = "file")
all_read :: proc(it: ^safejson.Items) -> bool {
	rest := strings.trim_space(it.text[min(it.at, len(it.text)):])
	return rest == (it.object ? "}" : "]")
}


// Pushes the list of an object's or array's members; false with nothing pushed
// for what isn't one, is too large or doesn't end
@(private = "file")
push_members :: proc(L: ^lua.State, text: string) -> bool {
	it := safejson.items(text)
	start := it.at
	if start >= len(text) do return false

	// Counted first, so nothing is made of what is refused
	count := 0
	for _ in safejson.next(&it) do count += 1
	fits := count <= MEMBERS_MAX && 3 * len(text) < state_room()
	if !all_read(&it) || !fits {
		return false
	}

	lua.L_checkstack(L, 4, "out of stack")
	lua.createtable(L, c.int(count), 0)
	it.at = start
	at: c.int = 1
	for name, value in safejson.next(&it) {
		lua.createtable(L, 0, 3)
		if it.object {
			said, whole := string_said(name)
			push_string(L, whole ? said : name)
			lua.setfield(L, -2, "name")
		}
		push_string(L, value)
		lua.setfield(L, -2, "json")

		if len(value) >= 2 && value[0] == '"' {
			said, whole := string_said(value[1:len(value) - 1])
			if whole {
				push_string(L, said)
				lua.setfield(L, -2, "text")
			}
		}
		lua.rawseti(L, -2, at)
		at += 1
	}
	return true
}


// What a JSON string's inside says (temp when it has escapes). Not `whole` with
// anything that could be read in two ways: a character by its number, an
// escape JSON doesn't have, a control character or bytes that aren't UTF-8
@(private)
string_said :: proc(inside: string) -> (said: string, whole: bool) {
	if !text_plain(inside) do return "", false
	if strings.index_byte(inside, '\\') < 0 do return inside, true

	sb := strings.builder_make(0, len(inside), context.temp_allocator)
	for i := 0; i < len(inside); i += 1 {
		if inside[i] != '\\' {
			strings.write_byte(&sb, inside[i])
			continue
		}

		i += 1
		if i >= len(inside) do return "", false
		switch inside[i] {
		case '"', '\\', '/': strings.write_byte(&sb, inside[i])
		case 'n':            strings.write_byte(&sb, '\n')
		case 't':            strings.write_byte(&sb, '\t')
		case 'r':            strings.write_byte(&sb, '\r')
		case 'b':            strings.write_byte(&sb, '\b')
		case 'f':            strings.write_byte(&sb, '\f')
		case:                return "", false
		}
	}
	return strings.to_string(sb), true
}


// Whether text is UTF-8 without control characters
@(private = "file")
text_plain :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 do return false
	}
	return utf8.valid_string(s)
}
