package savefile

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../process"

// Saves ended half way, as a crash would, and the next start: what is at the
// file's name is never written over, however it came there, and the user is told
// where the texts are, until they have seen it; a save that had ended leaves
// nothing of its own.
// The records tests write are those of a program gone (test_journal)


@(private = "file")
OLD :: "the original, longer than the text"

@(private = "file")
NEW :: "the new text"


// A fresh folder with a journal in it, which this thread's saves use (temp)
@(private = "file")
crash_dir :: proc(t: ^testing.T) -> (dir: string, path: string) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	err: os.Error
	dir, err = os.make_directory_temp(base, "typo-crash", context.temp_allocator)
	testing.expect(t, err == nil, "no temp folder")

	test_journal, _ = os.join_path({dir, "saves"}, context.temp_allocator)
	path, _ = os.join_path({dir, "file.txt"}, context.temp_allocator)
	return
}


@(private = "file")
crash_done :: proc(dir: string) {
	test_journal = ""
	test_stop = .None
	_ = os.remove_all(dir)
}


// Saves NEW over a file, ending at a point
@(private = "file")
crash_at :: proc(t: ^testing.T, path: string, point: Save_Point, loc := #caller_location) {
	test_stop = point
	text := NEW
	problem := save(path, {transmute([]u8)text})
	test_stop = .None
	testing.expect_value(t, problem, STOPPED, loc = loc)
	testing.expect_value(t, len(names_in(test_journal)), 1, loc = loc)
}


@(private = "file")
names_in :: proc(dir: string) -> []string {
	infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	names := make([]string, len(infos), context.temp_allocator)
	for info, i in infos do names[i] = info.name
	return names
}


@(private = "file")
text_at :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return string(data)
}


// Nothing of save's own is left beside the file or in the journal
@(private = "file")
expect_settled :: proc(t: ^testing.T, dir: string, loc := #caller_location) {
	testing.expect_value(t, len(names_in(test_journal)), 0, loc = loc)
	for name in names_in(dir) {
		testing.expectf(t, !is_temporary(name), "left behind: %s", name, loc = loc)
	}
}


// The text whole in its own file, the original as it was: both stay, and the
// user is told at every start until they have seen it. A new file's the same
@(test)
test_crash_before_replacing :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)

	_ = os.write_entire_file(path, OLD)
	crash_at(t, path, .Written)
	testing.expect_value(t, len(recover()), 1)
	testing.expect_value(t, len(recover()), 1)
	expect_told(t, dir, path, NEW)
	testing.expect_value(t, text_at(path), OLD)

	_ = os.remove(path)
	crash_at(t, path, .Written)
	expect_told(t, dir, path, NEW)
	testing.expect(t, !os.exists(path), "the file was made")
}


// In place, only the original left beside it: it goes, the text stays. One
// changed since keeps both, as nothing tells which the user wants
@(test)
test_crash_once_replaced :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	dir, path := crash_dir(t)
	defer crash_done(dir)

	_ = os.write_entire_file(path, OLD)
	crash_at(t, path, .Replaced)
	testing.expect_value(t, len(recover()), 0)
	testing.expect_value(t, text_at(path), NEW)
	expect_settled(t, dir)

	_ = os.write_entire_file(path, OLD)
	crash_at(t, path, .Replaced)
	_ = os.write_entire_file(path, "edited since")
	expect_told(t, dir, path, OLD)
	testing.expect_value(t, text_at(path), "edited since")
}


// The text never written whole: the original is as it was. A new file's part
// is all there is of it, so it is kept, and named
@(test)
test_crash_while_writing :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)

	_ = os.write_entire_file(path, OLD)
	crash_at(t, path, .Half_Written)
	testing.expect_value(t, len(recover()), 0)
	testing.expect_value(t, text_at(path), OLD)
	expect_settled(t, dir)

	_ = os.remove(path)
	crash_at(t, path, .Half_Written)
	expect_told(t, dir, path, NEW[:len(NEW) / 2])
	testing.expect(t, !os.exists(path), "half a file was made")
}


// A record of the format before may have the wrong hash of a whole text: that
// text is kept, and named. One not as long as it was to be still goes
@(test)
test_wrong_hash_of_an_older_record :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)
	_ = os.write_entire_file(path, OLD)

	crash_at(t, path, .Written)
	record_of_before()
	expect_told(t, dir, path, NEW)
	testing.expect_value(t, text_at(path), OLD)

	crash_at(t, path, .Half_Written)
	record_of_before()
	testing.expect_value(t, len(recover()), 0)
	testing.expect_value(t, text_at(path), OLD)
	expect_settled(t, dir)
}


// Makes the record there is one of the format before, with another hash
@(private = "file")
record_of_before :: proc() {
	path, _ := os.join_path({test_journal, names_in(test_journal)[0]}, context.temp_allocator)
	fields := strings.split(text_at(path), "\x00", context.temp_allocator)
	fields[0] = "typo save 1"
	fields[6] = "12345"
	_ = os.write_entire_file(path, strings.join(fields, "\x00", context.temp_allocator))
}


// Written where it is (hard links) and cut short: it stays as it is, whatever it
// was made since, a start of the new text or nothing included
@(test)
test_crash_in_place :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)
	other := strings.concatenate({path, ".link"}, context.temp_allocator)
	_ = os.write_entire_file(path, OLD)
	if os.link(path, other) != nil do return

	crash_at(t, path, .Half_In_Place)
	cut := NEW[:len(NEW) / 2]
	expect_told(t, dir, path, NEW)
	testing.expect_value(t, text_at(path), cut)

	for edited in ([]string{NEW[:3], "", "another's"}) {
		crash_at(t, path, .Half_In_Place)
		write_over(path, edited)
		expect_told(t, dir, path, NEW)
		testing.expect_value(t, text_at(path), edited)
		testing.expect_value(t, text_at(other), edited)
	}

	// Finished by hand: nothing to tell
	crash_at(t, path, .Half_In_Place)
	write_over(path, NEW)
	testing.expect_value(t, len(recover()), 0)
	expect_settled(t, dir)
}


// Writes a file where it is, as another program may
@(private = "file")
write_over :: proc(path, text: string) {
	f, err := os.open(path, {.Write})
	if err != nil do return

	_ = os.truncate(f, 0)
	_, _ = os.write_string(f, text)
	os.close(f)
}


// The file changed, or went, since: it stays so, and the new text stays where
// the user is told
@(test)
test_crash_then_changed :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)

	_ = os.write_entire_file(path, OLD)
	crash_at(t, path, .Written)
	_ = os.write_entire_file(path, "another program's")
	expect_told(t, dir, path, NEW)
	testing.expect_value(t, text_at(path), "another program's")

	_ = os.write_entire_file(path, OLD)
	crash_at(t, path, .Written)
	_ = os.remove(path)
	expect_told(t, dir, path, NEW)
	testing.expect(t, !os.exists(path), "a deleted file came back")
}


// Files that only look like save's, a record not whole or naming other files,
// and one of a program still running are all left alone
@(test)
test_crash_leaves_others_alone :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)
	_ = os.write_entire_file(path, OLD)
	lookalike := strings.concatenate({path, ".1-2-3.typo.tmp"}, context.temp_allocator)
	_ = os.write_entire_file(lookalike, "the user's")

	// A record naming a file save wouldn't make
	crash_at(t, path, .Written)
	name := names_in(test_journal)[0]
	record, _ := os.join_path({test_journal, name}, context.temp_allocator)
	r, whole, _ := record_read(record)
	testing.expect(t, whole, "the record isn't whole")
	changed, _ := strings.replace_all(text_at(record), r.tmp, path, context.temp_allocator)
	_ = os.write_entire_file(record, changed)
	testing.expect_value(t, len(recover()), 0)
	testing.expect_value(t, text_at(path), OLD)
	testing.expect_value(t, text_at(r.tmp), NEW)
	testing.expect_value(t, len(names_in(test_journal)), 0)
	_ = os.remove(r.tmp)

	// This process's own, as another window sees it
	crash_at(t, path, .Written)
	name = names_in(test_journal)[0]
	record, _ = os.join_path({test_journal, name}, context.temp_allocator)
	started, _ := process.process_running(os.get_pid())
	own := fmt.tprintf("%d-%x-9.save", os.get_pid(), started)
	own_path, _ := os.join_path({test_journal, own}, context.temp_allocator)
	_ = os.rename(record, own_path)
	testing.expect_value(t, len(recover()), 0)
	testing.expect_value(t, text_at(path), OLD)
	testing.expect(t, os.exists(own_path), "a running program's record was taken")

	// One whose process id is a service's by now, which can't be opened (4 is
	// always the System process)
	when ODIN_OS == .Windows {
		service, _ := os.join_path({test_journal, "4-1-9.save"}, context.temp_allocator)
		_ = os.rename(own_path, service)
		testing.expect_value(t, len(recover()), 1)
		testing.expect(t, !os.exists(service), "it is taken for a running program's")
	}

	testing.expect_value(t, text_at(lookalike), "the user's")
}


// Records of a newer typo's, in a format or at a stage this one doesn't know,
// stay as they are for it; one of this format cut short goes
@(test)
test_newer_records_stay :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)
	_ = os.write_entire_file(path, OLD)
	crash_at(t, path, .Written)
	name := names_in(test_journal)[0]
	record, _ := os.join_path({test_journal, name}, context.temp_allocator)
	whole := text_at(record)
	_ = os.remove(record)

	newer, _ := strings.replace(whole, "typo save 2", "typo save 3", 1, context.temp_allocator)
	Case :: struct {
		name, text: string,
		stays:      bool,
	}
	cases := []Case {
		{"0-1-1.save", newer, true},
		{"0-1-2.save", "typo save 12", true},
		{"0-1-3-later.save", whole, true},
		{"0-1-4.save", whole[:len(whole) - 1], false},
		{"0-1-5.save", "typo sa", false},
	}
	for c in cases {
		at, _ := os.join_path({test_journal, c.name}, context.temp_allocator)
		_ = os.write_entire_file(at, c.text)
		testing.expect_value(t, len(recover()), 0)
		testing.expectf(t, os.exists(at) == c.stays, "%s: %q", c.name, c.text)
		if c.stays do testing.expect_value(t, text_at(at), c.text)
		_ = os.remove(at)
	}
	testing.expect_value(t, text_at(path), OLD)
	testing.expect_value(t, len(names_in(test_journal)), 0)
}


// A full disk, found as the temporary file is made or written: the original stays
// as it is, one with hard links too, as only a folder that takes no new files has
// it written in place without a copy
@(test)
test_full_disk_keeps_the_original :: proc(t: ^testing.T) {
	dir, path := crash_dir(t)
	defer crash_done(dir)
	defer test_full = .None
	_ = os.write_entire_file(path, OLD)
	link, _ := os.join_path({dir, "link.txt"}, context.temp_allocator)
	text := NEW

	for linked in ([]bool{false, true}) {
		if linked do testing.expect_value(t, os.link(path, link), nil)

		for at in ([]Full_At{.Creating, .Writing}) {
			test_full = at
			problem := save(path, {transmute([]u8)text})
			test_full = .None
			testing.expectf(t, problem != "", "%v, linked %v: it was saved", at, linked)
			testing.expect_value(t, text_at(path), OLD)
			expect_settled(t, dir)
		}
	}
}


// Recovers, expecting the user told of one file, whose text is still there
@(private = "file")
expect_told :: proc(t: ^testing.T, dir, path, text: string, loc := #caller_location) {
	told := recover()
	testing.expect_value(t, len(told), 1, loc = loc)
	testing.expect_value(t, len(names_in(test_journal)), 1, loc = loc)
	if len(told) != 1 do return

	// Kept until seen
	told_seen(told[0].record)
	testing.expect_value(t, len(names_in(test_journal)), 0, loc = loc)

	line := told[0].line
	testing.expectf(t, strings.contains(line, path), "%q", line, loc = loc)
	for name in names_in(dir) {
		if !is_temporary(name) do continue

		kept, _ := os.join_path({dir, name}, context.temp_allocator)
		testing.expect_value(t, text_at(kept), text, loc = loc)
		testing.expectf(t, strings.contains(line, name), "%q", line, loc = loc)
		_ = os.remove(kept)
		return
	}
	testing.fail_now(t, "the text wasn't kept", loc = loc)
}
