package ipc

// Messages between a running typo and `typo <file>` started in one of its
// terminals, or another typo window. Every message is a frame: its payload's
// length (u32, little endian), then the payload, a list of fields each ended
// by a NUL byte (which no path can contain). The first field names the
// protocol and its version.
//
//   request:  "typo-ipc/1" "open" <absolute path>...
//             "typo-ipc/1" "edit" ("wait" | "go") (<absolute path> <line> <column>)...
//             "typo-ipc/1" "raise" <project folder>   (the window showing it)
//   reply:    "typo-ipc/1" ("ok" | "error") <message>...
//
// "edit" is an open with places (0 for none) or one that waits: its reply is
// followed, once the files' panes have all closed, by a second "ok" reply.
// An open without either goes as "open", which older windows read too

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"


// The environment variable that names a typo's endpoint, set in its terminals
ENV_NAME :: "TYPO_IPC"

PROTOCOL :: "typo-ipc/1"

MAX_MESSAGE    :: 64 * 1024 // payload bytes
MAX_PATHS      :: 256
MAX_PATH_BYTES :: 4096
MAX_LINES      :: MAX_PATHS + 1 // a reply's messages

FRAME_HEADER :: 4

Command :: enum {
	Open,  // open files in the window
	Raise, // come to the front if showing the project (its folder the path)
}

@(private = "file")
COMMAND_NAMES := [Command]string {
	.Open  = "open",
	.Raise = "raise",
}

// The word of an open with places or a wait, and its flag's values
@(private = "file")
EDIT_WORD :: "edit"
@(private = "file")
EDIT_WAIT :: "wait"
@(private = "file")
EDIT_GO :: "go"

// The most digits a line or column has in a request, and the largest it sends
@(private = "file")
MAX_DIGITS :: 18
@(private = "file")
MAX_NUMBER :: 999_999_999_999_999_999

Request :: struct {
	command: Command,
	paths:   []string,
	places:  []Place, // Open: one per path, or none
	wait:    bool,    // Open: the second reply comes once the files' panes have closed
	caller:  int,     // the client's process id, set by the server; 0 if unknown
}

// Where a file opens: a 1-based line and column (in characters); 0 for none
Place :: struct {
	line:   int,
	column: int,
}

Reply :: struct {
	ok:       bool,
	messages: []string, // shown to the user, one per line
	wait:     ^Slot,    // the handler's to fill once the files close (an open that waits)
}

Decode_Error :: enum {
	None,
	Truncated,     // a field without its NUL
	Wrong_Version, // another protocol or version
	Bad_Command,
	Bad_Status,
	No_Paths,
	Too_Many,
	Bad_Path,      // empty, too long, not UTF-8 or not absolute
	Bad_Place,     // an edit's line or column that isn't a number
	Bad_Text,      // a reply message that isn't UTF-8
}


// --- Frames ------------------------------------------------------------------------

// The payload length a frame header gives; false if it is over MAX_MESSAGE
frame_length :: proc(header: [FRAME_HEADER]u8) -> (n: int, ok: bool) {
	header := header
	length, _ := endian.get_u32(header[:], .Little)
	if length > MAX_MESSAGE do return 0, false

	return int(length), true
}


// The fields as one frame, header included; false if they don't fit
@(private)
encode_frame :: proc(fields: []string, allocator := context.allocator) -> ([]u8, bool) {
	size := 0
	for f in fields do size += len(f) + 1
	if size > MAX_MESSAGE do return nil, false

	frame := make([]u8, FRAME_HEADER + size, allocator)
	endian.put_u32(frame[:FRAME_HEADER], .Little, u32(size))

	at := FRAME_HEADER
	for f in fields {
		at += copy(frame[at:], f)
		frame[at] = 0
		at += 1
	}
	return frame, true
}


// The protocol a payload names in its first field, or "" if it has none
payload_protocol :: proc(payload: []u8) -> string {
	end := -1
	for b, i in payload {
		if b == 0 {
			end = i
			break
		}
	}
	return end >= 0 ? string(payload[:end]) : ""
}


// Splits a payload into its NUL-ended fields, which point into it: the
// protocol (checked against `protocol`), the command or status, and the rest
// (the list allocated)
@(private)
decode_fields :: proc(
	payload: []u8,
	protocol := PROTOCOL,
	allocator := context.allocator,
) -> (
	word: string,
	rest: []string,
	err: Decode_Error,
) {
	if len(payload) == 0 || payload[len(payload) - 1] != 0 {
		return "", nil, .Truncated
	}

	// Each field ends with a NUL
	count := 0
	for b in payload {
		if b == 0 do count += 1
	}

	text := string(payload)
	if next_field(&text) != protocol do return "", nil, .Wrong_Version
	if count < 2 do return "", nil, .None

	word = next_field(&text)
	rest = make([]string, count - 2, allocator)
	for &field in rest do field = next_field(&text)
	return word, rest, .None
}


// Takes the field at the start of `text`, up to its NUL
@(private = "file")
next_field :: proc(text: ^string) -> string {
	end := strings.index_byte(text^, 0)
	field := text[:end]
	text^ = text[end + 1:]
	return field
}


// --- Requests ----------------------------------------------------------------------

// The request as a frame; false if it has no paths or doesn't fit in one
encode_request :: proc(req: Request, allocator := context.allocator) -> ([]u8, bool) {
	if len(req.paths) == 0 || len(req.paths) > MAX_PATHS {
		return nil, false
	}

	if len(req.places) != 0 && len(req.places) != len(req.paths) {
		return nil, false
	}

	fields := make([dynamic]string, context.temp_allocator)
	if req.command != .Open || (!req.wait && !has_places(req.places)) {
		append(&fields, PROTOCOL, COMMAND_NAMES[req.command])
		append(&fields, ..req.paths)
		return encode_frame(fields[:], allocator)
	}

	// An edit: each path with its place
	append(&fields, PROTOCOL, EDIT_WORD, req.wait ? EDIT_WAIT : EDIT_GO)
	for path, i in req.paths {
		place := len(req.places) > 0 ? req.places[i] : {}
		line := fmt.tprint(clamp(place.line, 0, MAX_NUMBER))
		column := fmt.tprint(clamp(place.column, 0, MAX_NUMBER))
		append(&fields, path, line, column)
	}
	return encode_frame(fields[:], allocator)
}


@(private = "file")
has_places :: proc(places: []Place) -> bool {
	for p in places {
		if p != {} do return true
	}
	return false
}


// Reads a request's payload. The paths point into `payload`; only their list
// is allocated. Each path must be absolute UTF-8, not empty, not too long
decode_request :: proc(
	payload: []u8,
	allocator := context.allocator,
) -> (
	req: Request,
	err: Decode_Error,
) {
	word, paths := decode_fields(payload, allocator = allocator) or_return
	if word == EDIT_WORD {
		defer delete(paths, allocator)
		return decode_edit(paths, allocator)
	}
	defer if err != .None do delete(paths, allocator)

	// The command
	found := false
	for name, command in COMMAND_NAMES {
		if word == name {
			req.command = command
			found = true
		}
	}
	if !found do return {}, .Bad_Command

	// Its paths: one project for raise
	most := req.command == .Raise ? 1 : MAX_PATHS
	if len(paths) == 0 do return {}, .No_Paths
	if len(paths) > most do return {}, .Too_Many
	for path in paths {
		if !valid_path(path) do return {}, .Bad_Path
	}

	req.paths = paths
	return req, .None
}


// An edit's fields after its word: the flag, then a path, a line and a column
// for each file
@(private = "file")
decode_edit :: proc(
	fields: []string,
	allocator := context.allocator,
) -> (
	req: Request,
	err: Decode_Error,
) {
	if len(fields) == 0 do return {}, .No_Paths

	switch fields[0] {
	case EDIT_WAIT: req.wait = true
	case EDIT_GO:   req.wait = false
	case:           return {}, .Bad_Command
	}

	// Its files, three fields each
	files := fields[1:]
	if len(files) == 0 do return {}, .No_Paths
	if len(files) % 3 != 0 do return {}, .Truncated
	n := len(files) / 3
	if n > MAX_PATHS do return {}, .Too_Many

	paths := make([]string, n, allocator)
	places := make([]Place, n, allocator)
	for i in 0 ..< n {
		path := files[3 * i]
		line, line_ok := parse_number(files[3 * i + 1])
		column, column_ok := parse_number(files[3 * i + 2])
		if !valid_path(path) {
			err = .Bad_Path
		} else if !line_ok || !column_ok {
			err = .Bad_Place
		}
		if err != .None {
			delete(paths, allocator)
			delete(places, allocator)
			return {}, err
		}

		paths[i] = path
		places[i] = {line, column}
	}

	req.command = .Open
	req.paths = paths
	req.places = places
	return req, .None
}


// Decimal digits only, at most MAX_DIGITS
@(private = "file")
parse_number :: proc(s: string) -> (n: int, ok: bool) {
	if s == "" || len(s) > MAX_DIGITS {
		return 0, false
	}

	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + int(c - '0')
	}
	return n, true
}


request_destroy :: proc(req: ^Request, allocator := context.allocator) {
	delete(req.paths, allocator)
	delete(req.places, allocator)
	req^ = {}
}


@(private = "file")
valid_path :: proc(path: string) -> bool {
	if path == "" || len(path) > MAX_PATH_BYTES {
		return false
	}
	if !utf8.valid_string(path) do return false

	return os.is_absolute_path(path)
}


// --- Replies -----------------------------------------------------------------------

// The reply as a frame; NULs in its messages are dropped. False if it doesn't
// fit in one
encode_reply :: proc(reply: Reply, allocator := context.allocator) -> ([]u8, bool) {
	if len(reply.messages) > MAX_LINES do return nil, false

	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, PROTOCOL, reply.ok ? "ok" : "error")
	for m in reply.messages {
		clean, _ := strings.remove_all(m, "\x00", context.temp_allocator)
		append(&fields, clean)
	}
	return encode_frame(fields[:], allocator)
}


// Reads a reply's payload; the messages point into `payload`, only their list
// is allocated
decode_reply :: proc(
	payload: []u8,
	allocator := context.allocator,
) -> (
	reply: Reply,
	err: Decode_Error,
) {
	word, messages := decode_fields(payload, allocator = allocator) or_return
	defer if err != .None do delete(messages, allocator)

	// The status
	switch word {
	case "ok":    reply.ok = true
	case "error": reply.ok = false
	case:         return {}, .Bad_Status
	}

	// Its messages
	if len(messages) > MAX_LINES do return {}, .Too_Many
	for m in messages {
		if !utf8.valid_string(m) do return {}, .Bad_Text
	}

	reply.messages = messages
	return reply, .None
}
