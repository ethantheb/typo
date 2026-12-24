package recovery

// Copies of unsaved text, for when typo ends without the user having saved it
// (a crash, the power). Each is a file of its own in one folder: a head with what
// is known of the document, then its text as it is. The app decides when copies
// are made and offered (src/unsaved_copies.odin); here are their files.
//
// A copy is written under a new name, flushed to disk, and only then is the one
// before it deleted (Folder in folder.odin), so whenever typo ends one of them is
// whole. The head begins with a hash of all that follows it, so one cut short or
// changed is told from a whole one. What is read back is checked as any file from
// outside is: its size first, the head within HEAD_MAX, every number and length.
// The head's fields end in a zero byte each, as savefile's records' do: a path
// can't hold one, there is nothing nested to parse, and bytes that aren't UTF-8
// stay as they are

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import "../longpath"
import "../savefile"


// The text a copy may have, at most: more is neither written nor read
TEXT_MAX :: 1 << 30

// The head at most: two paths of the longest the system takes, and the rest
@(private)
HEAD_MAX :: 256 * 1024

// How a copy's file begins; its format's version ends it
@(private)
FORMAT :: "typo unsaved "

@(private)
START :: FORMAT + "1"

// The start, the hash, then the fields hashed: head_text's
@(private = "file")
HEAD_FIELDS :: 11

// What a copy says of its document
Facts :: struct {
	path:  string, // the file's full path
	root:  string, // the folder of the project it was open in, "" for a lone file's
	gone:  bool,   // it wasn't on disk: never saved yet, or deleted there
	bom:   bool,   // it starts with a byte order mark, not in the text
	hash:  u64,    // of the version on disk the text comes from, all its bytes
	size:  i64,    // and that version's stamp
	mtime: i64,
	time:  i64,    // when the copy was made, Unix time in nanoseconds
}

// What a file in the folder is
State :: enum {
	Whole,
	Torn,       // typo's, but cut short or changed
	Newer,      // of a format a newer typo has
	Foreign,    // not a copy of typo's
	Unreadable, // it can't be read now
}


// The head's fields that are hashed, each ended by a zero byte (temp)
@(private = "file")
head_text :: proc(f: Facts, length: int) -> string {
	return fmt.tprintf(
		"%s\x00%s\x00%d\x00%d\x00%x\x00%d\x00%d\x00%d\x00%d\x00",
		f.path,
		f.root,
		int(f.gone),
		int(f.bom),
		f.hash,
		f.size,
		f.mtime,
		f.time,
		length,
	)
}


// Writes a copy to a file that isn't there yet, flushed to disk, the text in
// `parts`. Returns why it couldn't be, or "" (temp); nothing is left then
write :: proc(path: string, f: Facts, parts: [][]u8) -> (problem: string) {
	length := 0
	for part in parts do length += len(part)
	if length > TEXT_MAX do return "the text is too large"
	if strings.index_byte(f.path, 0) >= 0 || strings.index_byte(f.root, 0) >= 0 {
		return "a path has a zero byte in it"
	}

	// The hash comes first in the file, so before the text is written
	head := head_text(f, length)
	hash := savefile.hash_begin()
	savefile.hash_add(hash, transmute([]u8)head)
	for part in parts do savefile.hash_add(hash, part)
	start := fmt.tprintf("%s\x00%016x\x00", START, savefile.hash_end(hash))
	if len(start) + len(head) > HEAD_MAX do return "a path is too long"

	file, err := os.open(longpath.utf8(path), {.Write, .Create, .Excl}, {.Read_User, .Write_User})
	if err != nil do return fmt.tprintf("it can't be made (%s)", os.error_string(err))

	err = write_all(file, {transmute([]u8)start, transmute([]u8)head}, parts)
	if err == nil do err = os.sync(file)
	if close_err := os.close(file); err == nil {
		err = close_err
	}
	if err != nil {
		problem = fmt.tprintf("writing it failed (%s)", os.error_string(err))
		_ = os.remove(longpath.utf8(path))
	}
	return problem
}


// Pieces up to this are gathered into blocks this large: a text edited a lot is
// in many small ones, each a call to the system otherwise
@(private = "file")
BLOCK :: 1 << 20


@(private = "file")
write_all :: proc(file: ^os.File, lists: ..[][]u8) -> os.Error {
	block := make([dynamic]u8, 0, BLOCK, runtime.heap_allocator())
	defer delete(block)

	for parts in lists {
		for part in parts {
			if len(block) + len(part) > BLOCK {
				write_one(file, block[:]) or_return
				clear(&block)
			}
			if len(part) >= BLOCK {
				write_one(file, part) or_return
				continue
			}
			append(&block, ..part)
		}
	}
	return write_one(file, block[:])
}


@(private = "file")
write_one :: proc(file: ^os.File, bytes: []u8) -> os.Error {
	if len(bytes) == 0 do return nil

	written, err := os.write(file, bytes)
	if err == nil && written != len(bytes) {
		return .Short_Write
	}
	return err
}


// Reads a copy's head and checks the whole file against its hash, a block at a
// time: Whole only if everything is as it was written. `text_hash` is of the
// text. The facts are temp, and given for Whole only
verify :: proc(path: string) -> (f: Facts, length: int, text_hash: u64, state: State) {
	file, size, opened := open_copy(path)
	if opened != .Whole do return {}, 0, 0, opened
	defer os.close(file)

	head: Head
	head, state = read_head(file, size)
	if state != .Whole do return {}, 0, 0, state

	block := make([]u8, BLOCK, runtime.heap_allocator())
	defer delete(block, runtime.heap_allocator())

	all := savefile.hash_begin()
	text := savefile.hash_begin()
	savefile.hash_add(all, transmute([]u8)head.hashed)
	for at := head.text_at; at < size; {
		n, err := os.read_at(file, block[:min(i64(len(block)), size - at)], at)
		if n <= 0 do return {}, 0, 0, .Unreadable

		savefile.hash_add(all, block[:n])
		savefile.hash_add(text, block[:n])
		at += i64(n)
		if err != nil && at < size {
			return {}, 0, 0, .Unreadable
		}
	}
	if savefile.hash_end(all) != head.hash do return {}, 0, 0, .Torn
	return head.facts, head.length, savefile.hash_end(text), .Whole
}


// Reads a whole copy: its facts (temp) and its text (owned). No text unless
// Whole
read :: proc(path: string, allocator := context.allocator) -> (f: Facts, text: []u8, state: State) {
	file, size, opened := open_copy(path)
	if opened != .Whole do return {}, nil, opened
	defer os.close(file)

	head: Head
	head, state = read_head(file, size)
	if state != .Whole do return {}, nil, state

	text = make([]u8, head.length, allocator)
	for at := 0; at < len(text); {
		n, err := os.read_at(file, text[at:], head.text_at + i64(at))
		at += max(n, 0)
		if n <= 0 || err != nil && at < len(text) {
			delete(text, allocator)
			return {}, nil, .Unreadable
		}
	}

	hash := savefile.hash_begin()
	savefile.hash_add(hash, transmute([]u8)head.hashed)
	savefile.hash_add(hash, text)
	if savefile.hash_end(hash) != head.hash {
		delete(text, allocator)
		return {}, nil, .Torn
	}
	return head.facts, text, .Whole
}


// A copy's facts (temp), its text not looked at: Whole says no more than that the
// head is and the file is as long as it says
read_facts :: proc(path: string) -> (f: Facts, state: State) {
	file, size, opened := open_copy(path)
	if opened != .Whole do return {}, opened
	defer os.close(file)

	head: Head
	head, state = read_head(file, size)
	return head.facts, state
}


// --- Reading the head --------------------------------------------------------------

@(private = "file")
Head :: struct {
	facts:   Facts,
	hash:    u64,
	hashed:  string, // the fields the hash covers
	text_at: i64,    // where the text starts
	length:  int,    // the text's
}


// Opens a file that may be a copy: a plain one, no larger than a copy can be.
// `state` is Whole when it opened
@(private = "file")
open_copy :: proc(path: string) -> (file: ^os.File, size: i64, state: State) {
	info, stat_err := os.stat_do_not_follow_links(longpath.utf8(path), context.temp_allocator)
	if stat_err != nil do return nil, 0, .Unreadable
	if info.type != .Regular do return nil, 0, .Foreign

	err: os.Error
	file, err = os.open(longpath.utf8(path))
	if err != nil do return nil, 0, .Unreadable

	size, err = os.file_size(file)
	if err != nil {
		os.close(file)
		return nil, 0, .Unreadable
	}
	return file, size, .Whole
}


// Reads the head and holds it to what write gives: Whole once the file is as
// long as it says, its text not read yet
@(private = "file")
read_head :: proc(file: ^os.File, size: i64) -> (head: Head, state: State) {
	bytes := make([]u8, int(min(size, HEAD_MAX)), context.temp_allocator)
	n := 0
	for n < len(bytes) {
		got, err := os.read_at(file, bytes[n:], i64(n))
		if got <= 0 do return {}, .Unreadable
		n += got
		if err != nil && n < len(bytes) {
			return {}, .Unreadable
		}
	}

	// Never written, or its space on disk was, not what goes there
	text := string(bytes)
	if all_zero(bytes) do return {}, .Torn
	if !strings.has_prefix(text, FORMAT) {
		cut_short := strings.has_prefix(FORMAT, strings.trim_right(text, "\x00"))
		return {}, cut_short ? .Torn : .Foreign
	}

	fields: [HEAD_FIELDS]string
	at, hashed_at := 0, 0
	for &field, i in fields {
		end := strings.index_byte(text[at:], 0)
		if end < 0 do return {}, .Torn

		field = text[at:at + end]
		at += end + 1
		if i == 0 && field != START {
			return {}, .Newer
		}
		if i == 1 do hashed_at = at
	}

	ok: bool
	head, ok = parse_fields(fields)
	if !ok || head.length < 0 || head.length > TEXT_MAX {
		return {}, .Torn
	}
	head.hashed = text[hashed_at:at]
	head.text_at = i64(at)
	if head.text_at + i64(head.length) != size do return {}, .Torn
	return head, .Whole
}


@(private = "file")
parse_fields :: proc(fields: [HEAD_FIELDS]string) -> (head: Head, ok: bool) {
	f := &head.facts
	head.hash = strconv.parse_u64_of_base(fields[1], 16) or_return
	f.path = fields[2]
	f.root = fields[3]
	f.gone = parse_flag(fields[4]) or_return
	f.bom = parse_flag(fields[5]) or_return
	f.hash = strconv.parse_u64_of_base(fields[6], 16) or_return
	f.size = strconv.parse_i64_of_base(fields[7], 10) or_return
	f.mtime = strconv.parse_i64_of_base(fields[8], 10) or_return
	f.time = strconv.parse_i64_of_base(fields[9], 10) or_return
	head.length = strconv.parse_int(fields[10], 10) or_return
	return head, f.path != ""
}


@(private = "file")
parse_flag :: proc(field: string) -> (on: bool, ok: bool) {
	return field == "1", field == "0" || field == "1"
}


@(private = "file")
all_zero :: proc(bytes: []u8) -> bool {
	for b in bytes {
		if b != 0 do return false
	}
	return true
}


// The hash verify gives of a text
text_hash :: proc(text: []u8) -> u64 {
	state := savefile.hash_begin()
	savefile.hash_add(state, text)
	return savefile.hash_end(state)
}
