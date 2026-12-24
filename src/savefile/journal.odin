package savefile

// The saves under way, each written down in a file of its own (a record) in the
// journal's folder before it makes anything beside the file it saves, and taken
// out once nothing of its own is left there. A record a program left as it ended
// (a crash, the power) names what the save had made, so the next start (recover)
// tells its files from any other's by more than their names.
//
// What is at a file's name is never written over then, as nothing tells a file
// the save left from one changed since. A save's own files go once they hold
// nothing the file doesn't: the save had ended (its record says so, record_done),
// the text is in place, or was never written whole. Only a replace that stopped
// half way, the file moved aside and nothing at its name, is finished. Else
// nothing is touched, and the user is told where the texts are; the record stays
// until they have seen it (told_seen).
//
// A record's name says whose it is (process id and start time) and how far its
// save was (Stage), so a running program's are left alone. Without a folder set
// (tests) nothing is written down

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "../longpath"
import "../process"


// How far a record's save was, as its name ends
@(private = "file")
Stage :: enum {
	Begun,
	In_Place, // it writes the original where it is, which may be cut short
	Done,     // it ended, saved or not: only files it couldn't delete are left
}

@(private = "file")
STAGE_EXT := [Stage]string {
	.Begun    = ".save",
	.In_Place = "-inplace.save",
	.Done     = "-done.save",
}

// The first and last fields of a whole record: its format's version ends the first
@(private = "file")
RECORD_FORMAT :: "typo save "

@(private = "file")
RECORD_START :: RECORD_FORMAT + "2"

// The format before, the same but for its hash: of a text of some lengths, or
// saved in pieces, it could be another than the text's (hash.odin)
@(private = "file")
RECORD_START_1 :: RECORD_FORMAT + "1"

@(private = "file")
RECORD_END :: "end"

// How long a record whose folder isn't there (a drive not mounted) is kept
@(private = "file")
RECORD_KEPT :: 90 * 24 * time.Hour

@(private = "file")
journal: struct {
	folder: string, // set once, before anything saves
	pid:    int,
	start:  u64,    // when this process started, as the system has it
}

// A save as its record has it
@(private)
Record :: struct {
	target:  string,
	tmp:     string, // the new text's file
	backup:  string, // where a replace moves the original
	existed: bool,
	length:  i64,    // the new text's
	hash:    u64,
	unsure:  bool,   // the hash may be wrong (RECORD_START_1)
}

// A file whose save a crash cut short and recover left as it is
Told :: struct {
	line:   string, // what the user should know (temp)
	record: string, // its record, kept until they have seen that (temp)
}

// Where a file of a record's is
@(private = "file")
Presence :: enum {
	Gone,
	There,
	Unknown, // it can't be looked at now
	Other,   // something other than a file
}

// Points where a test ends a save as a crash would
@(private)
Save_Point :: enum {
	None,
	Half_Written,  // half of the temporary file
	Written,       // all of it
	Moved_Aside,   // a replace that failed half way
	Replaced,      // in place, the original at its backup name
	Half_In_Place, // half of the original, written where it is
}

@(private, thread_local)
test_stop: Save_Point

// For tests: this thread's journal folder, its records those of a program gone
@(private, thread_local)
test_journal: string

STOPPED :: "stopped by a test"


// Sets the journal's folder (made when first needed), kept until the program
// ends. Before any thread saves
journal_set :: proc(folder: string) {
	heap := runtime.heap_allocator()
	delete(journal.folder, heap)
	journal.folder = strings.clone(folder, heap)
	journal.pid = os.get_pid()
	journal.start, _ = process.process_running(journal.pid)
}


// --- Writing records ---------------------------------------------------------------

@(private = "file")
journal_folder :: proc() -> string {
	return test_journal != "" ? test_journal : journal.folder
}


// Writes a save down, flushed to disk. Returns its record's path (temp), or ""
// if it can't be: the save goes on without one
@(private)
record_begin :: proc(r: Record) -> string {
	if journal_folder() == "" || !os.is_absolute_path(r.target) {
		return ""
	}

	text := strings.join(
		{
			RECORD_START,
			r.target,
			r.tmp,
			r.backup,
			r.existed ? "1" : "0",
			fmt.tprint(r.length),
			fmt.tprint(r.hash),
			RECORD_END,
		},
		"\x00",
		context.temp_allocator,
	)

	path := record_name(.Begun)
	flags := os.File_Flags{.Write, .Create, .Trunc, .Excl}
	f, err := os.open(longpath.utf8(path), flags)
	if err != nil {
		_ = os.make_directory_all(longpath.utf8(journal_folder()))
		f, err = os.open(longpath.utf8(path), flags)
		if err != nil do return ""
	}

	if write_parts(f, {transmute([]u8)text}) != "" {
		_ = delete_file(path)
		return ""
	}
	return path
}


// From here the save writes the original where it is: what is there may be the
// new text cut short. Returns the record's new path (temp)
@(private)
record_in_place :: proc(record: string) -> string {
	return record_stage(record, .In_Place)
}


// The save ended, and a file of its own is still to be deleted: a later start
// only does that. Returns the record's new path (temp)
@(private)
record_done :: proc(record: string) -> string {
	return record_stage(record, .Done)
}


@(private = "file")
record_stage :: proc(record: string, stage: Stage) -> string {
	if record == "" do return ""

	stem := strings.trim_suffix(record, STAGE_EXT[stage_of(record)])
	renamed := strings.concatenate({stem, STAGE_EXT[stage]}, context.temp_allocator)
	if renamed == record || os.exists(longpath.utf8(renamed)) {
		return renamed
	}
	err, _ := move(record, renamed)
	return err == .None ? renamed : record
}


@(private = "file")
stage_of :: proc(name: string) -> Stage {
	switch {
	case strings.has_suffix(name, STAGE_EXT[.In_Place]): return .In_Place
	case strings.has_suffix(name, STAGE_EXT[.Done]):     return .Done
	}
	return .Begun
}


// The save is over: its record goes, unless a file of its own is left that
// another program holds (deleted later, and the record then, leftovers.odin)
@(private)
record_end :: proc(record: string) {
	if record == "" || leftover_of(record) {
		return
	}
	_ = delete_file(record)
}


// A new record's path (temp)
@(private = "file")
record_name :: proc(stage: Stage) -> string {
	n := sync.atomic_add(&counter, 1)
	name := fmt.tprintf("%d-%x-%d%s", journal.pid, journal.start, n, STAGE_EXT[stage])
	path, _ := os.join_path({journal_folder(), name}, context.temp_allocator)
	return path
}


@(private)
hash_parts :: proc(parts: [][]u8) -> (length: i64, hash: u64) {
	state := hash_begin()
	for part in parts {
		length += i64(len(part))
		hash_add(state, part)
	}
	return length, hash_end(state)
}


// --- After a crash -----------------------------------------------------------------

// Ends the saves programs that are gone left under way: those of files on this
// computer, or with `remote` those of files elsewhere, which can keep it waiting.
// Returns what the user should know, for each file left as it is (temp). Ends
// early once `stop` is set. Any thread, whatever saves meanwhile: nothing is
// written over
recover :: proc(remote := false, stop: ^bool = nil) -> []Told {
	folder := journal_folder()
	if folder == "" do return nil

	infos, err := os.read_all_directory_by_path(
		longpath.utf8(folder),
		context.temp_allocator,
	)
	if err != nil do return nil

	told := make([dynamic]Told, context.temp_allocator)
	for info in infos {
		if stop != nil && sync.atomic_load(stop) {
			break
		}
		if !left_behind(info.name) do continue

		path, _ := os.join_path({folder, info.name}, context.temp_allocator)
		r, whole, read := record_read(path)
		if !read do continue
		if is_remote(r.target) != remote do continue

		// This program's from here, so another window starting leaves it alone.
		// Of two at it at once one gets it
		stage := stage_of(info.name)
		claimed := record_name(stage)
		if !take(path, claimed) do continue

		// One not whole: its save hadn't made anything yet
		if !whole {
			_ = delete_file(claimed)
			continue
		}

		settled, line := recover_save(r, stage, claimed)
		if line != "" {
			append(&told, Told{line, claimed})
			continue
		}
		if settled || time.since(info.modification_time) > RECORD_KEPT {
			record_end(claimed)
		}
	}
	return told[:]
}


// The user has seen what recover told: its record goes, the files stay
told_seen :: proc(record: string) {
	_ = delete_file(record)
}


// Whether a record is of a program that isn't running anymore
@(private = "file")
left_behind :: proc(name: string) -> bool {
	if !strings.has_suffix(name, STAGE_EXT[.Begun]) do return false

	fields := strings.split(name, "-", context.temp_allocator)
	if len(fields) < 3 do return false
	if len(fields) > 3 && stage_of(name) == .Begun {
		return false // a stage of a newer typo's
	}
	pid, pid_ok := strconv.parse_int(fields[0], 10)
	start, start_ok := strconv.parse_u64_of_base(fields[1], 16)
	if !pid_ok || !start_ok {
		return false
	}

	return !process.still_runs(pid, start)
}


// A record as written (temp); not `whole` if it is cut short, or names files a
// save wouldn't, nor `read` if it can't be read now, or is of a format this typo
// doesn't know (a newer one's, which ends its saves itself)
@(private)
record_read :: proc(path: string) -> (r: Record, whole: bool, read: bool) {
	data, err := os.read_entire_file(longpath.utf8(path), context.temp_allocator)
	if err != nil do return

	fields := strings.split(string(data), "\x00", context.temp_allocator)
	known := fields[0] == RECORD_START || fields[0] == RECORD_START_1
	if strings.has_prefix(fields[0], RECORD_FORMAT) && !known {
		return
	}
	read = true
	if len(fields) != 8 || !known || fields[7] != RECORD_END {
		return
	}

	r = Record{target = fields[1], tmp = fields[2], backup = fields[3]}
	r.unsure = fields[0] == RECORD_START_1
	r.existed = fields[4] == "1"
	length_ok, hash_ok: bool
	r.length, length_ok = strconv.parse_i64_of_base(fields[5], 10)
	r.hash, hash_ok = strconv.parse_u64_of_base(fields[6], 10)
	if !length_ok || !hash_ok {
		return
	}

	return r, own_name(r.target, r.tmp) && own_name(r.target, r.backup), true
}


// Whether a name is one temporary_name gives for a target: beside it
@(private = "file")
own_name :: proc(target, name: string) -> bool {
	if !is_temporary(name) || !strings.has_prefix(name, target) {
		return false
	}
	rest := name[len(target):]
	return strings.has_prefix(rest, ".") && !strings.contains_any(rest, `/\`)
}


// Ends one save a crash left. Not settled while its files can't be looked at;
// `told` is what the user should know, if anything (temp)
@(private = "file")
recover_save :: proc(r: Record, stage: Stage, record: string) -> (settled: bool, told: string) {
	target := presence(r.target)
	tmp := presence(r.tmp)
	backup := presence(r.backup)
	if target == .Unknown || tmp == .Unknown || backup == .Unknown {
		return false, ""
	}

	// A folder that isn't there may be on a drive not mounted now
	if target == .Gone && presence(os.dir(r.target)) != .Other {
		return false, ""
	}
	if tmp == .Other || backup == .Other {
		return true, ""
	}

	// The save had ended, or its text is in place: what is left of it goes
	over := stage == .Done
	if !over && target == .There {
		same, read := holds_text(r.target, r)
		if !read do return false, ""
		over = same
	}
	if over {
		if tmp == .There do discard(r.tmp, record)
		if backup == .There do discard(r.backup, record)
		return true, ""
	}

	// The new text. One never written whole left the original as it was
	whole := false
	if tmp == .There {
		read: bool
		whole, read = holds_text(r.tmp, r)
		if !read do return false, ""
	}
	if tmp == .There && !whole && !maybe_whole(r) {
		started := !empty(r.tmp)
		untouched := r.existed && target == .There && backup == .Gone
		if untouched || !started {
			discard(r.tmp, record)
			return true, ""
		}
	}

	// Moved aside by a replace that stopped half way: finished, unless a file
	// comes meanwhile
	if whole && backup == .There && target == .Gone {
		if finish_replace(r, record) do return true, ""

		target, tmp, backup = presence(r.target), presence(r.tmp), presence(r.backup)
	}

	// Nothing left of it: it hadn't begun, or the file went since. One written
	// where it is without a copy may be cut short
	if tmp == .Gone && backup == .Gone {
		cut := stage == .In_Place && target == .There
		return true, cut ? told_where(r, stage, tmp, backup) : ""
	}
	return true, told_where(r, stage, tmp, backup)
}


// Whether a file holds the text a save was writing. `read` is false when that
// can't be told now
@(private = "file")
holds_text :: proc(path: string, r: Record) -> (holds: bool, read: bool) {
	info, stat_err := os.stat(longpath.utf8(path), context.temp_allocator)
	if stat_err != nil do return false, false
	if info.size != r.length do return false, true

	length, hash := hash_file(path) or_return
	return length == r.length && hash == r.hash, true
}


// Whether the new text's file may be whole though its hash isn't the record's: it
// is as long as it, and the record's may be wrong
@(private = "file")
maybe_whole :: proc(r: Record) -> bool {
	if !r.unsure do return false

	info, err := os.stat(longpath.utf8(r.tmp), context.temp_allocator)
	return err != nil || info.size == r.length
}


// A file's length and hash, as a record has its text's; not `read` if it can't
// be now
@(private)
hash_file :: proc(path: string) -> (length: i64, hash: u64, read: bool) {
	text, err := os.read_entire_file(longpath.utf8(path), context.allocator)
	defer delete(text)
	if err != nil do return

	length, hash = hash_parts({text})
	return length, hash, true
}


@(private = "file")
empty :: proc(path: string) -> bool {
	info, err := os.stat(longpath.utf8(path), context.temp_allocator)
	return err == nil && info.size == 0
}


// What the user is told of a save left unfinished: where its texts are (temp)
@(private = "file")
told_where :: proc(r: Record, stage: Stage, tmp, backup: Presence) -> string {
	sb := strings.builder_make(context.temp_allocator)
	if stage == .In_Place {
		fmt.sbprintf(&sb, "%s may be cut short: typo ended while writing it.", r.target)
	} else {
		fmt.sbprintf(&sb, "%s wasn't saved before typo ended.", r.target)
	}

	if tmp == .There {
		whole, _ := holds_text(r.tmp, r)
		what := whole ? "The text being saved" : "The part of the text written"
		fmt.sbprintf(&sb, " %s is in %s.", what, r.tmp)
	}
	if backup == .There {
		new_text, _ := holds_text(r.backup, r)
		what := new_text ? "The text being saved" : "The version before it"
		fmt.sbprintf(&sb, " %s is in %s.", what, r.backup)
	}
	if tmp != .There && backup != .There {
		strings.write_string(&sb, " There is no copy of the text it was saving.")
	}
	return strings.to_string(sb)
}


@(private = "file")
presence :: proc(path: string) -> Presence {
	info, err := os.lstat(longpath.utf8(path), context.temp_allocator)
	switch {
	case err == .Not_Exist:     return .Gone
	case err != nil:            return .Unknown
	case info.type != .Regular: return .Other
	}
	return .There
}
