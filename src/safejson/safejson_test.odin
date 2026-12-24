package safejson

import "core:encoding/json"
import "core:math/rand"
import "core:strings"
import "core:testing"
import "core:thread"


@(private = "file")
nested :: proc(open, inside, close: string, levels: int) -> string {
	context.allocator = context.temp_allocator
	return strings.concatenate({
		strings.repeat(open, levels),
		inside,
		strings.repeat(close, levels),
	})
}


// What the scan counts, brackets in strings left out
@(test)
test_scan_counts :: proc(t: ^testing.T) {
	shape, too_deep := scan(`{"a": [1, 2, {"b": "[[{\"[{"}], "c": null}`)
	testing.expect(t, !too_deep)
	testing.expect_value(t, shape.depth, 3)
	testing.expect_value(t, shape.objects, 2)
	testing.expect_value(t, shape.keys, 3)

	// As many arrays and objects as allowed, and one more
	_, too_deep = scan(nested("[", "", "]", 10), 10)
	testing.expect(t, !too_deep, "ten levels were refused")
	_, too_deep = scan(nested("[", "", "]", 11), 10)
	testing.expect(t, too_deep, "eleven levels weren't refused")
}


// Text at the limit is read on a thread with an ordinary stack; text past it
// is refused, also where a string cut at a line break hides the brackets from
// a scan that reads on to the next quote
@(test)
test_deep_text :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	read_at_limit :: proc(ok: ^bool) {
		text := nested(`{"a":`, "1", "}", MAX_DEPTH)
		_, problem := parse(text)

		s: struct {
			b: int,
		}
		unknown := strings.concatenate({`{"b": 2, "c": `, text[5:len(text) - 1], "}"})
		ok^ = problem == .None && unmarshal(unknown, &s) == .None && s.b == 2
		free_all(context.temp_allocator)
	}
	ok: bool
	worker := thread.create_and_start_with_poly_data(&ok, read_at_limit)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, ok, "text at the limit wasn't read")

	deep := nested("[", "", "]", 200_000)
	hidden := []string {
		deep,
		strings.concatenate({"[\"a\n,", deep, "]"}),
		strings.concatenate({"{\"a\n:", deep, "}"}),
	}
	for text in hidden {
		_, problem := parse(text)
		testing.expect_value(t, problem, Problem.Too_Deep)

		s: struct {
			a: int,
		}
		testing.expect_value(t, unmarshal(text, &s), Problem.Too_Deep)
		_, fields_ok := unmarshal_fields(text, &s)
		testing.expect(t, !fields_ok)
	}

	// Comments, over which core's tokenizer recurses, aren't JSON
	comments := strings.concatenate({strings.repeat("//\n", 200_000), "1"})
	_, problem := parse(comments)
	testing.expect_value(t, problem, Problem.Invalid)
}


// Whatever the text, the scan finds at least the depth core's tokenizer does
@(test)
test_scan_never_counts_less :: proc(t: ^testing.T) {
	PIECES := [?]string{"\"", "\\", "\n", "[", "{", "]", "}", ",", ":", "u", "0", "'", "/", "*"}

	for _ in 0 ..< 20_000 {
		sb := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< 24 do strings.write_string(&sb, rand.choice(PIECES[:]))
		text := strings.to_string(sb)

		// As core reads it
		tokens := json.make_tokenizer(text, .JSON)
		depth, deepest := 0, 0
		for {
			token, _ := json.get_token(&tokens)
			if token.kind == .EOF do break

			#partial switch token.kind {
			case .Open_Brace, .Open_Bracket:
				depth += 1
				deepest = max(deepest, depth)
			case .Close_Brace, .Close_Bracket:
				depth -= 1
			}
		}

		shape, _ := scan(text)
		if !testing.expectf(t, shape.depth >= deepest, "%q: %d", text, shape.depth) do return
	}
}


// Bytes that aren't UTF-8 are read as U+FFFD, each its own, and lose neither
// the message nor what is beside them
@(test)
test_text_not_utf8 :: proc(t: ^testing.T) {
	value, problem := parse("{\"k\xe9\": \"caf\xe9 \xe2\x82 é\", \"n\": 1}")
	testing.expect_value(t, problem, Problem.None)

	object, is_object := value.(json.Object)
	if !testing.expect(t, is_object) do return
	testing.expect_value(t, object["k\uFFFD"].(json.String) or_else "", "caf\uFFFD \uFFFD\uFFFD é")
	testing.expect_value(t, object["n"].(json.Integer) or_else 0, 1)
}


// A float that no int holds isn't a whole number
@(test)
test_whole_numbers :: proc(t: ^testing.T) {
	value, _ := parse("[2.0, -2e3, 1e999, -1e999, 1e30]")
	list := value.(json.Array)
	wants := [?]Maybe(int){2, -2000, nil, nil, nil}
	for want, i in wants {
		n, ok := whole(list[i].(json.Float))
		wanted, any := want.?
		testing.expectf(t, ok == any && n == wanted, "%v: %d %v", list[i], n, ok)
	}

	nan := transmute(f64)u64(0x7ff8_0000_0000_0000)
	_, ok := whole(nan)
	testing.expect(t, !ok)
}


// One field of another type leaves the others read, and keeps its value
@(test)
test_unmarshal_fields :: proc(t: ^testing.T) {
	Thing :: struct {
		name:  string,
		count: int `json:"n"`,
		list:  []string,
		width: f32,
	}

	thing := Thing{count = -1, width = 3}
	text := `{"name": {"first": "x"}, "n": 4, "newer": [1, {}], "list": ["a", "b"], "width": "w"}`
	unread, ok := unmarshal_fields(text, &thing)
	testing.expect(t, ok)
	testing.expect_value(t, len(unread), 2)
	testing.expect_value(t, unread[0], "name")
	testing.expect_value(t, unread[1], "width")
	testing.expect_value(t, thing.name, "")
	testing.expect_value(t, thing.count, 4)
	testing.expect_value(t, thing.width, 3)
	testing.expect_value(t, len(thing.list), 2)

	for bad in ([]string{"", "[1]", `{"n": 4`, "not json", `{"n": 4 "x"}`}) {
		_, ok = unmarshal_fields(bad, &thing)
		testing.expectf(t, !ok, "%q was read", bad)
	}
	testing.expect(t, has_field(Thing, "n") && !has_field(Thing, "count"))
}


// A message's own members are found however deep its others go
@(test)
test_items :: proc(t: ^testing.T) {
	deep := nested(`{"id":[`, "", "]}", 100_000)
	text := strings.concatenate({`{"result": `, deep, ` , "id" : 7 }`}, context.temp_allocator)
	id, found := member(text, "id")
	testing.expect(t, found)
	testing.expect_value(t, id, "7")

	it := items(` [1, "a,]", {"b": [2, 3]}, []] `)
	want := [?]string{"1", `"a,]"`, `{"b": [2, 3]}`, "[]"}
	for value in want {
		_, got, ok := next(&it)
		testing.expect(t, ok)
		testing.expect_value(t, got, value)
	}
	_, _, more := next(&it)
	testing.expect(t, !more)

	// Cut short, or not JSON: it stops
	for bad in ([]string{"", "{", `{"a"`, `{"a":`, "[", "7", `{"a": 1, b`}) {
		cut := items(bad)
		for _ in 0 ..< 4 do _, _, _ = next(&cut)
		_, _, more = next(&cut)
		testing.expectf(t, !more, "%q goes on", bad)
	}
	_, found = member(`[1]`, "id")
	testing.expect(t, !found)
}
