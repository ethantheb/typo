package recovery

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import "../process"

// The names of the copies' files, which say what must be known without reading
// one: whose it is, which document's, how new, and how often restoring it
// ended typo.
//
//	<process id>-<its start, hex>-<document>-<generation>-<tries>[t<day>-<days>].unsaved
//
// With a "t" the user knows of it, and days are counted (expiry.odin). A copy kept
// aside (discarded, or never to be offered again) ends in ".unsaved.aside". Anything
// else in the folder isn't typo's, and is never touched


EXT :: ".unsaved"

@(private)
ASIDE_EXT :: EXT + ".aside"

// A typo, as the system knows it: a process id comes again, not with the same
// start (0 where the system doesn't tell it)
Owner :: struct {
	pid:     int,
	started: u64,
}

Name :: struct {
	owner:      Owner,
	document:   u64,  // which of the owner's documents
	generation: u64,  // the document's copies count up: the last is the newest
	tries:      int,  // times in a row that offering or restoring it ended typo, if this one too
	told:       bool, // the user knows of it, so its days count (expiry.odin)
	day:        i64,  // told: the day last counted, since 1970
	days:       int,  // and how many were
	aside:      bool, // kept, but never offered again
}


// This process
own :: proc() -> Owner {
	pid := os.get_pid()
	started, _ := process.process_running(pid)
	return {pid, started}
}


// Whether a copy's typo is gone. When that can't be told it is taken to run:
// its copies are left alone
gone :: proc(owner: Owner) -> bool {
	return !process.still_runs(owner.pid, owner.started)
}


// A copy's file name (temp)
name_text :: proc(n: Name) -> string {
	return fmt.tprintf(
		"%s-%d%s%s",
		name_start(n),
		n.tries,
		n.told ? fmt.tprintf("t%d-%d", n.day, n.days) : "",
		n.aside ? ASIDE_EXT : EXT,
	)
}


// What a copy's file name starts with, which stays as its days are counted (temp)
name_start :: proc(n: Name) -> string {
	return fmt.tprintf("%d-%x-%d-%d", n.owner.pid, n.owner.started, n.document, n.generation)
}


// Reads a file name; false for any that name_text wouldn't give
name_parse :: proc(text: string) -> (n: Name, ok: bool) {
	stem := text
	switch {
	case strings.has_suffix(stem, ASIDE_EXT):
		stem = strings.trim_suffix(stem, ASIDE_EXT)
		n.aside = true
	case strings.has_suffix(stem, EXT):
		stem = strings.trim_suffix(stem, EXT)
	case:
		return
	}
	if at := strings.index_byte(stem, 't'); at >= 0 {
		day, _, days := strings.partition(stem[at + 1:], "-")
		n.told = true
		n.day = strconv.parse_i64_of_base(day, 10) or_return
		n.days = strconv.parse_int(days, 10) or_return
		stem = stem[:at]
	}

	fields := strings.split(stem, "-", context.temp_allocator)
	if len(fields) != 5 do return

	n.owner.pid = strconv.parse_int(fields[0], 10) or_return
	n.owner.started = strconv.parse_u64_of_base(fields[1], 16) or_return
	n.document = strconv.parse_u64_of_base(fields[2], 10) or_return
	n.generation = strconv.parse_u64_of_base(fields[3], 10) or_return
	n.tries = strconv.parse_int(fields[4], 10) or_return

	// Numbers have one way to be written: "+1", "01" and "1_0" aren't typo's
	return n, name_text(n) == text
}


// A copy's path in the folder (temp)
path_of :: proc(folder: string, n: Name) -> string {
	return in_folder(folder, name_text(n))
}


@(private)
in_folder :: proc(folder, name: string) -> string {
	path, _ := os.join_path({folder, name}, context.temp_allocator)
	return path
}
