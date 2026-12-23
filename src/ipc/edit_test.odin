package ipc

import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Opens with places, and opens that wait for their files to close (`typo
// file:line:column`, `typo --wait`)


@(private = "file")
ROOT :: `C:\work\` when ODIN_OS == .Windows else "/work/"


@(private = "file")
abs_path :: proc(name: string) -> string {
	return strings.concatenate({ROOT, name}, context.temp_allocator)
}


@(private = "file")
fields_payload :: proc(fields: ..string) -> []u8 {
	sb := strings.builder_make(context.temp_allocator)
	for f in fields {
		strings.write_string(&sb, f)
		strings.write_byte(&sb, 0)
	}
	return sb.buf[:]
}


// An open with places or a wait goes as "edit", read back as it was sent; a
// plain one still goes as "open", which older windows read
@(test)
test_edit_round_trip :: proc(t: ^testing.T) {
	paths := []string{abs_path("a.md"), abs_path("b.odin")}
	places := []Place{{12, 5}, {}}
	frame, ok := encode_request({.Open, paths, places, true, 0}, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, payload_word(frame[FRAME_HEADER:]), "edit")

	req, err := decode_request(frame[FRAME_HEADER:], context.temp_allocator)
	testing.expect_value(t, err, Decode_Error.None)
	testing.expect(t, req.command == .Open && req.wait)
	testing.expect_value(t, len(req.paths), 2)
	testing.expect_value(t, len(req.places), 2)
	if len(req.places) == 2 {
		testing.expect_value(t, req.paths[1], paths[1])
		testing.expect_value(t, req.places[0], Place{12, 5})
		testing.expect_value(t, req.places[1], Place{})
	}

	// Places without a wait, and a line past what a request carries
	far := Request{command = .Open, paths = paths[:1], places = {{max(int), 0}}}
	frame, ok = encode_request(far, context.temp_allocator)
	req, err = decode_request(frame[FRAME_HEADER:], context.temp_allocator)
	testing.expect(t, ok && err == .None && !req.wait)
	testing.expect(t, len(req.places) == 1 && req.places[0].line == 999_999_999_999_999_999)

	// Neither: "open"
	plain, _ := encode_request({.Open, paths, {{}, {}}, false, 0}, context.temp_allocator)
	testing.expect_value(t, payload_word(plain[FRAME_HEADER:]), "open")

	// Places that don't match the paths aren't sent
	_, mismatched := encode_request({.Open, paths, {{1, 1}}, false, 0}, context.temp_allocator)
	testing.expect(t, !mismatched)
	free_all(context.temp_allocator)
}


@(test)
test_edit_rejects_malformed :: proc(t: ^testing.T) {
	good := abs_path("a.md")
	Case :: struct {
		payload: []u8,
		want:    Decode_Error,
	}
	cases := []Case {
		{fields_payload(PROTOCOL, "edit"), .No_Paths},
		{fields_payload(PROTOCOL, "edit", "wait"), .No_Paths},
		{fields_payload(PROTOCOL, "edit", "later", good, "1", "1"), .Bad_Command},
		{fields_payload(PROTOCOL, "edit", "go", good, "1"), .Truncated},
		{fields_payload(PROTOCOL, "edit", "go", good, "x", "1"), .Bad_Place},
		{fields_payload(PROTOCOL, "edit", "go", good, "1", "-1"), .Bad_Place},
		{fields_payload(PROTOCOL, "edit", "go", good, "", "1"), .Bad_Place},
		{fields_payload(PROTOCOL, "edit", "go", good, "1234567890123456789", "1"), .Bad_Place},
		{fields_payload(PROTOCOL, "edit", "go", "relative.md", "1", "1"), .Bad_Path},
		{fields_payload(PROTOCOL, "edit", "go", good, "1", "1", good, "2", "x"), .Bad_Place},
	}
	for c, i in cases {
		req, err := decode_request(c.payload, context.temp_allocator)
		testing.expectf(t, err == c.want, "case %d: got %v, want %v", i, err, c.want)
		testing.expectf(t, req.paths == nil && req.places == nil, "case %d: kept", i)
	}
	free_all(context.temp_allocator)
}


// The second field of a payload
@(private = "file")
payload_word :: proc(payload: []u8) -> string {
	fields := strings.split(string(payload), "\x00", context.temp_allocator)
	return len(fields) > 1 ? fields[1] : ""
}


// --- Waiting -----------------------------------------------------------------------

@(private = "file")
Waiting :: struct {
	mutex: sync.Mutex,
	slots: [dynamic]^Slot, // the handler's references, one per open that waits
}


@(private = "file")
wait_handler :: proc(req: Request, userdata: rawptr) -> Reply {
	if !req.wait do return {ok = true}

	w := (^Waiting)(userdata)
	slot := slot_new()
	sync.guard(&w.mutex)
	append(&w.slots, slot)
	return {ok = true, wait = slot}
}


@(private = "file")
Client :: struct {
	endpoint: string,
	reply:    Reply,
	err:      Send_Error,
	done:     bool, // atomic
}


@(private = "file")
client_send :: proc(c: ^Client) {
	c.reply, c.err = send(c.endpoint, {.Open, {abs_path("COMMIT_EDITMSG")}, nil, true, 0})
	free_all(context.temp_allocator)
	sync.atomic_store(&c.done, true)
}


// A client waiting for its files holds its connection until the window fills
// its slot (the files closed), or stops; meanwhile the window answers others
@(test)
test_wait_holds_the_connection :: proc(t: ^testing.T) {
	when !HOLDS_CONNECTIONS {
		return
	}

	w: Waiting
	defer delete(w.slots)
	s: Server
	testing.expect(t, server_start(&s, wait_handler, &w))
	defer server_stop(&s)

	// Two waiting clients
	clients: [2]Client
	threads: [2]^thread.Thread
	for &c, i in clients {
		c.endpoint = s.endpoint
		threads[i] = thread.create_and_start_with_poly_data(&c, client_send)
	}
	testing.expect(t, wait_until(proc(w: ^Waiting) -> bool {
		sync.guard(&w.mutex)
		return len(w.slots) == 2
	}, &w), "the opens didn't come")

	// More connections than MAX_CLIENTS go on meanwhile
	for _ in 0 ..< MAX_CLIENTS + 2 {
		reply, err := send(s.endpoint, {command = .Open, paths = {abs_path("a.md")}})
		testing.expect(t, err == .None && reply.ok)
	}
	time.sleep(100 * time.Millisecond)
	for &c in clients {
		testing.expect(t, !sync.atomic_load(&c.done), "returned before its files closed")
	}

	// One's files close: it returns, the other still waits
	sync.lock(&w.mutex)
	first := w.slots[0]
	sync.unlock(&w.mutex)
	_ = slot_fill(first, .Ok, "")
	slot_release(first)
	one_done := wait_until(proc(c: ^[2]Client) -> bool { return done_count(c) == 1 }, &clients)
	testing.expect(t, one_done, "didn't return once its files closed")
	time.sleep(100 * time.Millisecond)
	testing.expect_value(t, done_count(&clients), 1)
	for &c in clients {
		if sync.atomic_load(&c.done) {
			testing.expect(t, c.err == .None && c.reply.ok)
		}
	}

	// The window closing ends the other's wait
	server_stop(&s)
	thread.join_multiple(..threads[:])
	for th in threads do thread.destroy(th)
	testing.expect_value(t, done_count(&clients), 2)

	sync.lock(&w.mutex)
	slot_release(w.slots[1])
	sync.unlock(&w.mutex)
}


@(private = "file")
done_count :: proc(clients: ^[2]Client) -> int {
	n := 0
	for &c in clients {
		if sync.atomic_load(&c.done) do n += 1
	}
	return n
}


// Waits up to two seconds for `done`
@(private = "file")
wait_until :: proc(done: proc(data: ^$T) -> bool, data: ^T) -> bool {
	for _ in 0 ..< 200 {
		if done(data) do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}
