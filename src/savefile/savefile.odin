package savefile

// Writing a file's new contents without losing the file: a temporary file
// beside it, flushed to disk, then put in its place, so a failed write never
// leaves it half written. The file stays the same file to everything else:
//  - a symbolic link is followed, and its target written;
//  - the file keeps its permissions (on Windows ReplaceFileW keeps its
//    attributes, ACLs, streams and creation time);
//  - a file with hard links is written in place, so every link sees the text;
//  - where the original can't be replaced (another program holds it open
//    without letting it be deleted), it is written in place too.
// Temporary names are unique (two windows saving one file don't collide).
// Runs on any thread

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"


// How many links are followed before giving up (a loop)
@(private = "file")
MAX_LINKS :: 16

// Counts temporary files, for unique names
@(private = "file")
counter: int


// Writes `parts`, one after another, as the file's new contents. Returns why
// it failed (temp), or ""
save :: proc(path: string, parts: [][]u8) -> (problem: string) {
	target := resolve_links(path)

	// What is there now: its permissions are kept, and hard links get the text
	// (one that can't be looked at is still there: it is replaced, not moved over)
	info, stat_err := os.stat(target, context.temp_allocator)
	exists := stat_err != .Not_Exist
	known := stat_err == nil
	if known && link_count(target) > 1 {
		return write_in_place(target, parts)
	}

	// The temporary file, flushed to disk
	n := sync.atomic_add(&counter, 1)
	tmp := fmt.tprintf("%s.%d-%d.typo.tmp", target, os.get_pid(), n)
	mode := known ? info.mode & os.Permissions_All : os.Permissions_Default_File
	if problem = write_new(tmp, parts, mode, known); problem != "" {
		_ = os.remove(tmp)
		return
	}

	// In place of the original
	replace_problem := replace(tmp, target, exists)
	if replace_problem == "" do return ""

	// The original gone and the new text only in the temporary file: it stays,
	// and the problem says where
	if !os.exists(target) {
		return fmt.tprintf("%s; the new text is in %s", replace_problem, tmp)
	}

	// Not replaceable (held open by another program): written in place
	_ = os.remove(tmp)
	if exists && write_in_place(target, parts) == "" {
		return ""
	}
	return replace_problem
}


// The file a path leads to: the path itself unless it is a symbolic link
// (temp)
resolve_links :: proc(path: string) -> string {
	current := path
	for _ in 0 ..< MAX_LINKS {
		info, err := os.lstat(current, context.temp_allocator)
		if err != nil || info.type != .Symlink {
			return current
		}

		link, link_err := os.read_link(current, context.temp_allocator)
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


// Creates `path` with `parts`, flushed to disk
@(private = "file")
write_new :: proc(path: string, parts: [][]u8, mode: os.Permissions, keep_mode: bool) -> string {
	f, err := os.open(path, {.Write, .Create, .Trunc, .Excl}, mode)
	if err != nil {
		return fmt.tprintf("it can't be created (%s)", os.error_string(err))
	}

	// The original's permissions, which the umask may have cut
	when ODIN_OS != .Windows {
		if keep_mode do _ = os.fchmod(f, mode)
	}
	return write_parts(f, parts)
}


// Writes the file where it is, truncated to the new contents
@(private = "file")
write_in_place :: proc(path: string, parts: [][]u8) -> string {
	// Truncated once open: opening with .Trunc fails on Windows (core:os asks
	// for TRUNCATE_EXISTING without the GENERIC_WRITE right it needs)
	f, err := os.open(path, {.Write})
	if err != nil {
		return fmt.tprintf("it can't be written (%s)", os.error_string(err))
	}
	if terr := os.truncate(f, 0); terr != nil {
		os.close(f)
		return fmt.tprintf("it can't be written (%s)", os.error_string(terr))
	}
	return write_parts(f, parts)
}


// Writes `parts` to `f`, flushes it to disk and closes it
@(private = "file")
write_parts :: proc(f: ^os.File, parts: [][]u8) -> string {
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
