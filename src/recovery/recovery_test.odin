package recovery

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Copies' files: written, read back, cut short and tampered with, taken over from
// a typo that is gone by one of two


// A typo that is gone: no process has this id
@(private = "file")
DEAD :: Owner{pid = 2147483646, started = 0x1234}

@(private = "file")
FACTS :: Facts {
	path  = "C:/project/a.txt",
	root  = "C:/project",
	bom   = true,
	hash  = 0xfeed_f00d_dead_beef,
	size  = 12,
	mtime = 34,
	time  = 1_700_000_000_000_000_000,
}


// A folder of copies in a fresh temp folder; not made yet, as at a first start
@(private = "file")
folder_begin :: proc(t: ^testing.T, f: ^Folder, owner: Owner) -> (dir: string) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	err: os.Error
	dir, err = os.make_directory_temp(base, "typo-unsaved", context.temp_allocator)
	testing.expect(t, err == nil, "no temp folder")
	folder_init(f, in_folder(dir, "unsaved"))
	f.owner = owner
	return
}


@(private = "file")
folder_end :: proc(f: ^Folder, dir: string) {
	folder_destroy(f)
	_ = os.remove_all(dir)
	free_all(context.temp_allocator)
}


@(private = "file")
put_text :: proc(t: ^testing.T, f: ^Folder, document: u64, text: string, loc := #caller_location) {
	testing.expect_value(t, put(f, document, FACTS, {transmute([]u8)text}), "", loc = loc)
}


@(private = "file")
names_in :: proc(dir: string) -> []string {
	infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	names := make([]string, len(infos), context.temp_allocator)
	for info, i in infos do names[i] = info.name
	return names
}


@(private = "file")
file_with :: proc(dir, name, text: string) -> string {
	path := in_folder(dir, name)
	_ = os.write_entire_file(path, transmute([]u8)text)
	return path
}


@(test)
test_names :: proc(t: ^testing.T) {
	names := []Name {
		{owner = DEAD, document = 1, generation = 2},
		{owner = DEAD, document = max(u64), generation = 1, tries = 2},
		{owner = DEAD, document = 1, generation = 1, told = true, day = 20_000, days = 13},
		{owner = DEAD, document = 1, generation = 1, aside = true},
	}
	for name in names {
		read, ok := name_parse(name_text(name))
		testing.expect(t, ok, name_text(name))
		testing.expect_value(t, read, name)
	}

	// Anything else isn't typo's
	others := []string {
		"notes.unsaved", ".unsaved", "1-2-3-4-5", "1-2-3-4-5.unsaved.txt", "1-2-3-4.unsaved",
		"01-2-3-4-5.unsaved", "1-2-3-4-+5.unsaved", "1-2-3-4-5-6.unsaved", "1-A-3-4-5.unsaved",
		"1-2-3-4-5t.unsaved", "1-2-3-4-5t6.unsaved", "1-2-3-4-5t6-7-8.unsaved",
		"1-2-3-4-5t6-07.unsaved", "1-2-3-4-5t-6-7.unsaved", "-1-2-3-4-5.unsaved",
	 "1-2-3-99999999999999999999-5.unsaved",
	}
	for other in others {
		_, ok := name_parse(other)
		testing.expect(t, !ok, other)
	}
	free_all(context.temp_allocator)
}


// What is written is read back, whatever bytes the text and paths have
@(test)
test_copy_read_back :: proc(t: ^testing.T) {
	f: Folder
	dir := folder_begin(t, &f, DEAD)
	defer folder_end(&f, dir)

	facts := FACTS
	facts.path = "C:/caf\xe9/\u043f.txt"
	large := strings.repeat("0123456789abcdef", 200_000, context.temp_allocator)
	larger := strings.repeat("0123456789abcdef", 330_001, context.temp_allocator)
	texts := [][]string {
		{}, {"", "one"}, {"\x00\xff\xfe", "", "b\r\n"}, {"a", large, "z"}, {larger},
		{larger[:len(larger) - 7]},
	}
	for parts, i in texts {
		path := in_folder(dir, fmt.tprintf("%d", i))
		bytes := make([][]u8, len(parts), context.temp_allocator)
		for part, k in parts do bytes[k] = transmute([]u8)part
		testing.expect_value(t, write(path, facts, bytes), "")

		whole := strings.concatenate(parts, context.temp_allocator)
		got, text, state := read(path, context.temp_allocator)
		testing.expect_value(t, state, State.Whole)
		testing.expect_value(t, got, facts)
		testing.expect(t, string(text) == whole)

		length: int
		hash: u64
		got, length, hash, state = verify(path)
		testing.expect_value(t, state, State.Whole)
		testing.expect_value(t, length, len(whole))
		testing.expect_value(t, hash, text_hash(transmute([]u8)whole))

		// Never over a file that is there
		testing.expect(t, write(path, facts, nil) != "")
	}
}


// A copy cut short anywhere, grown or with any byte changed is told from a whole
// one, by all that read it
@(test)
test_torn_copies :: proc(t: ^testing.T) {
	f: Folder
	dir := folder_begin(t, &f, DEAD)
	defer folder_end(&f, dir)

	path := in_folder(dir, "whole")
	text := "the text"
	testing.expect_value(t, write(path, FACTS, {transmute([]u8)text}), "")
	bytes, _ := os.read_entire_file(path, context.temp_allocator)
	whole := string(bytes)

	for cut in 0 ..< len(whole) {
		torn := file_with(dir, "torn", whole[:cut])
		_, _, _, state := verify(torn)
		testing.expectf(t, state == .Torn, "cut at %d: %v", cut, state)
	}

	for i in 0 ..< len(whole) {
		changed := strings.clone(whole, context.temp_allocator)
		(transmute([]u8)changed)[i] ~= 1
		torn := file_with(dir, "torn", changed)
		_, _, _, state := verify(torn)
		_, read_text, read_state := read(torn)
		testing.expectf(t, state != .Whole, "byte %d changed", i)
		testing.expect_value(t, read_state, state)
		testing.expect(t, read_text == nil)
	}

	zeros := strings.repeat("\x00", len(whole), context.temp_allocator)
	others := []string{strings.concatenate({whole, "x"}, context.temp_allocator), zeros}
	for other in others {
		_, _, _, state := verify(file_with(dir, "torn", other))
		testing.expect_value(t, state, State.Torn)
	}
}


// Heads no typo writes: nothing is taken from them, however large they say
// the text is
@(test)
test_hostile_copies :: proc(t: ^testing.T) {
	f: Folder
	dir := folder_begin(t, &f, DEAD)
	defer folder_end(&f, dir)

	head :: proc(length: string, path := "C:/a") -> string {
		fields := []string{START, "0", path, "", "0", "0", "0", "0", "0", "0", length, ""}
		return strings.join(fields, "\x00", context.temp_allocator)
	}
	long := strings.repeat("x", HEAD_MAX + 10, context.temp_allocator)
	cases := []struct {
		text:  string,
		state: State,
	} {
		{head("0"), .Torn}, // but for its hash as a whole one
		{head("-1"), .Torn},
		{head("9223372036854775807"), .Torn},
		{head("99999999999999999999999"), .Torn},
		{head("1073741825"), .Torn},
		{head("0", path = ""), .Torn},
		{head("0", path = long), .Torn},
		{"typo unsaved 2\x00what a newer typo writes", .Newer},
		{"the user's own file", .Foreign},
		{"typo", .Torn},
	}
	for c, i in cases {
		path := file_with(dir, "hostile", c.text)
		_, _, _, state := verify(path)
		testing.expectf(t, state == c.state, "case %d: %v", i, state)
		_, text, read_state := read(path)
		testing.expect_value(t, read_state, c.state)
		testing.expect(t, text == nil)
	}

	// As long as its head says, but longer than any copy: its text isn't read
	large, _ := os.open(file_with(dir, "large", head(fmt.tprint(TEXT_MAX + 1))), {.Write})
	size, _ := os.file_size(large)
	_ = os.truncate(large, size + TEXT_MAX + 1)
	_ = os.close(large)
	_, large_state := read_facts(in_folder(dir, "large"))
	testing.expect_value(t, large_state, State.Torn)
	_ = os.remove(in_folder(dir, "large"))

	// Not a file at all
	_ = os.make_directory(in_folder(dir, "folder"))
	_, _, _, state := verify(in_folder(dir, "folder"))
	testing.expect_value(t, state, State.Foreign)
	_, _, _, state = verify(in_folder(dir, "missing"))
	testing.expect_value(t, state, State.Unreadable)
}


// A new copy takes the place of the one before, which stays until then, and of one
// adopted
@(test)
test_newest_copy_kept :: proc(t: ^testing.T) {
	f: Folder
	dir := folder_begin(t, &f, own())
	defer folder_end(&f, dir)

	document := new_document(&f)
	put_text(t, &f, document, "one")
	put_text(t, &f, document, "two")
	names := names_in(f.path)
	testing.expect_value(t, len(names), 1)
	_, text, _ := read(in_folder(f.path, names[0]), context.temp_allocator)
	testing.expect_value(t, string(text), "two")

	// One that can't be written (its name is taken) leaves the last
	next := Name{owner = f.owner, document = document, generation = 3}
	_ = os.make_directory(path_of(f.path, next))
	three := "three"
	testing.expect(t, put(&f, document, FACTS, {transmute([]u8)three}) != "")
	testing.expect_value(t, len(names_in(f.path)), 2)

	// The next has another name
	put_text(t, &f, document, "three")
	testing.expect_value(t, len(names_in(f.path)), 2)
	_ = os.remove(path_of(f.path, next))

	same := new_document(&f)
	put_text(t, &f, same, "two")
	adopt(&f, document, same)
	testing.expect_value(t, len(names_in(f.path)), 2)
	put_text(t, &f, document, "three")
	testing.expect_value(t, len(names_in(f.path)), 1)

	drop(&f, document)
	testing.expect_value(t, len(names_in(f.path)), 0)
}


// The copies of a typo that is gone are found, newest first; a running one's
// never are
@(test)
test_orphans :: proc(t: ^testing.T) {
	dead, mine: Folder
	dir := folder_begin(t, &dead, DEAD)
	defer folder_end(&dead, dir)
	folder_init(&mine, dead.path)
	defer folder_destroy(&mine)

	document := new_document(&dead)
	put_text(t, &dead, document, "old")
	put_text(t, &mine, new_document(&mine), "mine")

	// typo ended while the next was being written
	torn := Name{owner = DEAD, document = document, generation = 2}
	file_with(dead.path, name_text(torn), "typo uns")
	file_with(dead.path, "notes.txt", "the user's")

	// This process's id as another had it before
	before := Name{owner = {mine.owner.pid, mine.owner.started - 1}, document = 1, generation = 1}
	reused := file_with(dead.path, name_text(before), "typo uns")
	testing.expect_value(t, len(orphans(&mine)), 2)
	_ = os.remove(reused)

	left := orphans(&mine)
	testing.expect_value(t, len(left), 1)
	if len(left) != 1 do return
	testing.expect_value(t, len(left[0]), 2)
	testing.expect_value(t, left[0][0], torn)
	testing.expect_value(t, left[0][1].generation, 1)
}


// Two typos starting at once: one gets the copy. It counts its tries, and can
// give it back or keep it aside
@(test)
test_claims :: proc(t: ^testing.T) {
	dead, a, b: Folder
	dir := folder_begin(t, &dead, DEAD)
	defer folder_end(&dead, dir)
	folder_init(&a, dead.path)
	defer folder_destroy(&a)
	folder_init(&b, dead.path)
	b.owner.started += 1
	defer folder_destroy(&b)

	put_text(t, &dead, new_document(&dead), "text")
	name := orphans(&a)[0][0]
	tell(&a, name)
	name = orphans(&b)[0][0]
	testing.expect(t, name.told)

	taken, ok := claim(&a, name, 1)
	testing.expect(t, ok)
	_, second := claim(&b, name, 1)
	testing.expect(t, !second, "two typos took one copy")
	testing.expect_value(t, len(orphans(&a)), 0)

	count_tries(&a, taken, 2)
	_, text, _ := read(taken_path(&a, taken), context.temp_allocator)
	testing.expect_value(t, string(text), "text")
	read_name, _ := name_parse(names_in(a.path)[0])
	testing.expect_value(t, read_name.tries, 2)

	give_back(&a, taken)
	testing.expect_value(t, taken_path(&a, taken), "")
	back := orphans(&a)
	testing.expect_value(t, len(back), 1)
	testing.expect_value(t, back[0][0], name)

	taken, _ = claim(&a, back[0][0], 2)
	aside, _ := set_aside(&a, taken, told = false)
	testing.expect(t, aside.aside && os.is_file(path_of(a.path, aside)))
	testing.expect_value(t, len(orphans(&a)), 0)
}
