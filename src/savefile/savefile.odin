package savefile

// Writing a file's new contents without losing the file: a temporary file
// beside it, flushed to disk, then put in its place, so a failed write never
// leaves it half written. The file stays the same file to everything else:
//  - a symbolic link is followed, and its target written;
//  - the file keeps its permissions (on Windows ReplaceFileW keeps its
//    attributes, ACLs, streams and creation time);
//  - a file with hard links is written in place, so every link sees the text;
//  - where the original is still there but can't be replaced (another
//    program holds it open without letting it be deleted, replacing it is
//    denied, a file system that can't replace), it is written in place too,
//    the temporary file kept until that is done;
//  - a new file never replaces one that came meanwhile, and an original that
//    can't be looked at is left alone.
// Temporary names are unique (two windows saving one file don't collide), and
// a file under one that another program holds is deleted later (leftovers.odin).
// What a crash leaves half way is ended at the next start (journal.odin).
// Paths go through longpath, so a file past MAX_PATH saves as any other.
// Runs on any thread

import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "../longpath"


// How many links are followed before giving up (a loop)
@(private = "file")
MAX_LINKS :: 16

// Counts temporary files and records, for unique names
@(private)
counter: int

// When this run started, for names no earlier run made: process ids come again
@(private = "file")
run_stamp := u32(time.time_to_unix_nano(time.now()) / 1_000_000) & 0xFFFFFF

// For tests: runs just before the temporary file is put in place
@(private, thread_local)
test_before_replace: proc(target: string)

// For tests: a full disk, found creating the temporary file or writing any
@(private)
Full_At :: enum {
	None,
	Creating,
	Writing,
}

@(private, thread_local)
test_full: Full_At

// What putting the temporary file in place of the original came to
@(private)
Replace_Outcome :: enum {
	Replaced,
	Held,   // the original is as it was and can't be replaced: written in place
	Failed, // the original is as it was, or a file that came meanwhile is
	Lost,   // the original isn't at its name anymore: the new text is in the temporary file
}


// Writes `parts`, one after another, as the file's new contents. Returns why
// it failed (temp), or ""
save :: proc(path: string, parts: [][]u8) -> (problem: string) {
	target := resolve_links(path)

	// What is there now: its permissions are kept, and hard links get the text
	// (one that can't be looked at is still there: it is replaced, not moved over)
	info, stat_err := os.stat(longpath.utf8(target), context.temp_allocator)
	exists := stat_err != .Not_Exist
	known := stat_err == nil
	linked := known && link_count(target) > 1

	// Written down before anything is made, for the next start should this one
	// end half way
	r := Record {
		target  = target,
		tmp     = temporary_name(target),
		backup  = temporary_name(target),
		existed = exists,
	}
	r.length, r.hash = hash_parts(parts)
	record := record_begin(r)
	defer if test_stop == .None do record_end(record)

	// The temporary file, flushed to disk. A file with hard links can do without
	// one, in a folder that takes no new files. Without one for another reason (a
	// full disk) writing in place could cut short the only copy
	tmp := r.tmp
	mode := known ? info.mode & os.Permissions_All : os.Permissions_Default_File
	denied: bool
	if problem, denied = write_new(tmp, parts, mode, known, record); problem != "" {
		if !denied || !linked {
			return
		}
		record = record_in_place(record)
		problem, _ = write_in_place(target, parts)
		return test_stop == .None ? problem : STOPPED
	}
	if test_stop == .Written do return STOPPED

	// In place of the original
	if test_before_replace != nil do test_before_replace(target)
	outcome, replace_problem := Replace_Outcome.Held, ""
	if !linked {
		outcome, replace_problem = replace(tmp, target, r.backup, exists, record)
	}
	switch outcome {
	case .Replaced:
		return ""

	case .Failed:
		discard(tmp, record)
		return replace_problem

	case .Lost:
		if test_stop != .None do return STOPPED
		return fmt.tprintf("%s; the new text is in %s", replace_problem, tmp)

	case .Held:
		// Written where it is; the temporary file goes once that is done, or
		// stays if the original was cut short
		record = record_in_place(record)
		in_place, touched := write_in_place(target, parts)
		if test_stop != .None do return STOPPED
		if in_place != "" && touched {
			return fmt.tprintf("%s; the new text is in %s", in_place, tmp)
		}
		discard(tmp, record)

		if in_place == "" do return ""
		if linked do replace_problem = in_place
		if read_only(target) do return "it is read-only"
		return replace_problem
	}
	return replace_problem
}


// A unique name beside `target` for a file of save's own (temp), which
// watchers skip (is_temporary)
@(private)
temporary_name :: proc(target: string) -> string {
	n := sync.atomic_add(&counter, 1)
	return fmt.tprintf("%s.%d-%x-%d.typo.tmp", target, os.get_pid(), run_stamp, n)
}


// The id of the process a temporary file of a save to `target` is from, both
// names without their folder; false for another file
temporary_owner :: proc(name, target: string) -> (pid: int, ok: bool) {
	if !is_temporary(name) do return 0, false

	rest := name
	for part in ([2]string{target, "."}) {
		if !strings.has_prefix(rest, part) do return 0, false
		rest = rest[len(part):]
	}

	dash := strings.index_byte(rest, '-')
	if dash < 0 do return 0, false
	return strconv.parse_int(rest[:dash], 10)
}


// The file a path leads to: the path itself unless it is a symbolic link
// (temp)
resolve_links :: proc(path: string) -> string {
	current := path
	for _ in 0 ..< MAX_LINKS {
		info, err := os.lstat(longpath.utf8(current), context.temp_allocator)
		if err != nil || info.type != .Symlink {
			return current
		}

		link, link_err := os.read_link(longpath.utf8(current), context.temp_allocator)
		if link_err != nil || link == "" {
			return current
		}

		// A relative link is relative to the link's folder
		if os.is_absolute_path(link) {
			current = link
		} else {
			joined, _ := os.join_path({os.dir(current), link}, context.temp_allocator)
			current = joined
		}
	}
	return current
}


// Creates `path` with `parts`, flushed to disk. Nothing of it is left if that
// fails; `denied` when the folder takes no new files
@(private = "file")
write_new :: proc(
	path: string,
	parts: [][]u8,
	mode: os.Permissions,
	keep_mode: bool,
	record: string,
) -> (
	problem: string,
	denied: bool,
) {
	f, err := os.open(longpath.utf8(path), {.Write, .Create, .Trunc, .Excl}, mode)
	if err == nil && test_full == .Creating {
		os.close(f)
		_ = delete_file(path)
		err = io.Error.Buffer_Full
	}
	if err != nil {
		why := fmt.tprintf("it can't be created (%s)", os.error_string(err))
		return why, err == .Permission_Denied
	}

	// The original's permissions, which the umask may have cut
	when ODIN_OS != .Windows {
		if keep_mode do _ = os.fchmod(f, mode)
	}

	problem = write_parts(f, test_stop == .Half_Written ? half(parts) : parts)
	if test_stop == .Half_Written do return STOPPED, false
	if problem != "" do discard(path, record)
	return problem, false
}


// Writes the file where it is, truncated to the new contents. `touched` once
// it was truncated: a failure after that leaves it cut short
@(private = "file")
write_in_place :: proc(path: string, parts: [][]u8) -> (problem: string, touched: bool) {
	// Truncated once open: opening with .Trunc fails on Windows (core:os asks
	// for TRUNCATE_EXISTING without the GENERIC_WRITE right it needs)
	f, err := os.open(longpath.utf8(path), {.Write})
	if err != nil {
		return fmt.tprintf("it can't be written (%s)", os.error_string(err)), false
	}
	if terr := os.truncate(f, 0); terr != nil {
		os.close(f)
		return fmt.tprintf("it can't be written (%s)", os.error_string(terr)), false
	}
	return write_parts(f, test_stop == .Half_In_Place ? half(parts) : parts), true
}


// The first half of the first part, for tests (temp)
@(private = "file")
half :: proc(parts: [][]u8) -> [][]u8 {
	cut := make([][]u8, 1, context.temp_allocator)
	cut[0] = parts[0][:len(parts[0]) / 2]
	return cut
}


// Writes `parts` to `f`, flushes it to disk and closes it
@(private)
write_parts :: proc(f: ^os.File, parts: [][]u8) -> string {
	if test_full == .Writing {
		os.close(f)
		return "writing it failed (the disk is full)"
	}

	for part in parts {
		if _, err := os.write(f, part); err != nil {
			os.close(f)
			return fmt.tprintf("writing it failed (%s)", os.error_string(err))
		}
	}

	if err := os.sync(f); err != nil {
		os.close(f)
		return fmt.tprintf("writing it to disk failed (%s)", os.error_string(err))
	}
	if err := os.close(f); err != nil {
		return fmt.tprintf("finishing it failed (%s)", os.error_string(err))
	}
	return ""
}


// Whether a path is one of save's temporary files (watchers skip them)
is_temporary :: proc(path: string) -> bool {
	return strings.has_suffix(path, ".typo.tmp")
}
