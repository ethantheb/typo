package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

// The perf suite's output (perf.odin). The console gets a line per phase (its
// time and the result nearest its limit), a phase that fails in full, and a
// summary; the log file (TYPO_PERF_LOG, else in the temp folder) gets every
// line, the app's own log too. A result's or a check's name comes last on its
// line, so the columns before it hold for any name


@(private = "file")
Report :: struct {
	mutex:      sync.Mutex, // the app's log lines come from any thread
	active:     bool,
	log:        ^os.File,
	log_path:   string, // owned
	color:      bool,
	quick:      bool,

	// The phase running
	in_phase:   bool,
	phase_text: strings.Builder, // its lines, shown whole if it fails
	failed:     bool,
	nearest:    Nearest,

	// The run
	planned:    int, // phases that run
	ran:        int,
	name_width: int,
	times:      [dynamic]Phase_Time,
	checks:     int,
	unjudged:   int, // quick: results over their limits, not held to them
}

// A phase's result nearest its limit, as a share of it
@(private = "file")
Nearest :: struct {
	name:  string, // owned
	unit:  string,
	value: f64,
	limit: f64,
}

@(private = "file")
Phase_Time :: struct {
	phase:  int,
	secs:   f64,
	frames: int,
}

@(private = "file")
report: Report

// Phase names longer than this put what follows them on a line of their own
@(private = "file")
NAME_WIDTH_MAX :: 44

// How many of the slowest phases the summary lists
@(private = "file")
SLOWEST_SHOWN :: 10

// A result this near its limit is marked on the console
@(private = "file")
NEAR_SHARE :: 0.8

@(private = "file")
GREEN :: "\x1b[32m"
@(private = "file")
RED :: "\x1b[1;31m"
@(private = "file")
YELLOW :: "\x1b[33m"
@(private = "file")
DIM :: "\x1b[2m"
@(private = "file")
RESET :: "\x1b[0m"


// Opens the log and prints the suite's heading. `planned` names the phases
// that run
report_begin :: proc(quick: bool, planned: []int) {
	sync.guard(&report.mutex)
	report.active = true
	report.quick = quick
	report.color = console_colors()
	report.planned = len(planned)
	for i in planned {
		report.name_width = max(report.name_width, strings.rune_count(PHASES[i].name))
	}
	report.name_width = min(report.name_width, NAME_WIDTH_MAX)

	// The log: where the caller asked, else in the temp folder
	path := os.get_env("TYPO_PERF_LOG", context.temp_allocator)
	if path == "" {
		tmp, _ := os.temp_directory(context.temp_allocator)
		path = fmt.tprintf("%s%ctypo-perf-%d.log", tmp, os.Path_Separator, os.get_pid())
	}
	report.log_path = strings.clone(path)
	report.log, _ = os.create(report.log_path)

	heading := "typo performance suite"
	if quick do heading = "typo performance suite, quick: results not held to their limits"
	to_console(heading)
	to_console(fmt.tprintf("The full log: %s", report.log_path))
	to_log(heading)
}


// Closes the log
report_end :: proc() {
	sync.guard(&report.mutex)
	report.active = false
	if report.log != nil do _ = os.close(report.log)
	report.log = nil

	delete(report.log_path)
	report.log_path = ""
	strings.builder_destroy(&report.phase_text)
	delete(report.nearest.name)
	report.nearest = {}
	delete(report.times)
	report.times = nil
}


// Takes a line of the app's log, from any thread: into the running phase's
// lines, else onto the console. False once the suite is over
report_app_log :: proc(message: string) -> bool {
	sync.guard(&report.mutex)
	if !report.active do return false

	add_line(message)
	return true
}


report_phase_begin :: proc(phase: int) {
	sync.guard(&report.mutex)
	report.in_phase = true
	report.failed = false
	strings.builder_reset(&report.phase_text)
	delete(report.nearest.name)
	report.nearest = {}

	report.ran += 1
	to_log("")
	to_log(fmt.tprintf("[%d/%d] %s", report.ran, report.planned, PHASES[phase].name))
}


// A line of the phase's own, as it explains a result or a check
report_note :: proc(format: string, args: ..any) {
	sync.guard(&report.mutex)
	add_line(fmt.tprintf("  %s", fmt.tprintf(format, ..args)))
}


// A result's line; true when it counts as over its limit (never in a quick run)
report_result :: proc(name: string, value: f64, unit: string, limit: f64) -> (over: bool) {
	sync.guard(&report.mutex)
	exceeds := limit > 0 && value > limit
	over = exceeds && !report.quick
	if over do report.failed = true
	if exceeds && report.quick {
		report.unjudged += 1
	}

	// Value, unit, limit and verdict, then the name
	limit_text := limit > 0 ? fmt.tprintf("limit %.4g", limit) : ""
	verdict := ""
	if exceeds {
		verdict = report.quick ? "over" : "OVER"
	}
	value_text := fmt.tprintf("%.3f", value)
	value_cells := fmt.tprintf("%s %s", right(value_text, 12), left(unit, 5))
	limit_cells := fmt.tprintf("%s %s", left(limit_text, 12), left(verdict, 4))
	add_line(fmt.tprintf("  %s %s  %s", value_cells, limit_cells, name))

	// The phase's result nearest its limit
	if limit > 0 && value / limit > nearest_share(report.nearest) {
		delete(report.nearest.name)
		report.nearest = {strings.clone(name), unit, value, limit}
	}
	return
}


// A check's line. A quiet one shows only when it fails
report_check :: proc(name: string, ok: bool, quiet := false) {
	sync.guard(&report.mutex)
	report.checks += 1
	if !ok do report.failed = true
	if ok && quiet {
		return
	}

	verdict := right(ok ? "ok" : "FAILED", 12)
	add_line(fmt.tprintf("  %s %s  %s", verdict, left("", 23), name))
}


// The phase's line on the console, or all its lines if it failed
report_phase_end :: proc(phase: int, secs: f64, frames: int) {
	sync.guard(&report.mutex)
	report.in_phase = false
	append(&report.times, Phase_Time{phase, secs, frames})
	to_log(fmt.tprintf("  (%.1f s, %d frames)", secs, frames))

	// Status, time, place and name, then the result nearest its limit
	name := PHASES[phase].name
	status := report.failed ? paint("FAILED", RED) : paint("ok    ", GREEN)
	place := fmt.tprintf("%d/%d", report.ran, report.planned)
	head := fmt.tprintf("%s %s %s  ", status, right(seconds(secs), 7), right(place, 7))
	near := nearest_text()

	switch {
	case near == "":
		to_console(fmt.tprintf("%s%s", head, name))
	case strings.rune_count(name) > report.name_width:
		// What follows a long name goes under it, where it goes for the others
		width := len(strip_color(head)) + report.name_width
		indent := strings.repeat(" ", width, context.temp_allocator)
		to_console(fmt.tprintf("%s%s", head, name))
		to_console(fmt.tprintf("%s  %s", indent, near))
	case:
		to_console(fmt.tprintf("%s%s  %s", head, pad(name), near))
	}

	// A failed phase in full, its failing lines marked
	if !report.failed do return
	text := strings.to_string(report.phase_text)
	for line in strings.split_lines_iterator(&text) {
		failing := strings.contains(line, "FAILED") || strings.contains(line, " OVER ")
		to_console(failing ? paint(line, RED) : line)
	}
}


// The slowest phases, the failures and the time taken; the last lines are
// those scripts read: "All N results within limits." or "N of M results
// over their limits:" and the failures
report_summary :: proc(results: int, failures: []string, total: time.Duration) {
	sync.guard(&report.mutex)

	// The slowest phases
	slowest := slice.clone(report.times[:], context.temp_allocator)
	slice.sort_by(slowest, proc(a, b: Phase_Time) -> bool {return a.secs > b.secs})
	add_line("")
	add_line("Slowest phases:")
	for t in slowest[:min(len(slowest), SLOWEST_SHOWN)] {
		add_line(fmt.tprintf("  %s  %s", right(seconds(t.secs), 7), PHASES[t.phase].name))
	}

	// What failed, or that nothing did. A quick run holds only checks
	add_line("")
	counted := report.quick ? report.checks : results
	what := report.quick ? "checks failed" : "results over their limits"
	switch {
	case len(failures) > 0:
		add_line(paint(fmt.tprintf("%d of %d %s:", len(failures), counted, what), RED))
		for f in failures do add_line(fmt.tprintf("  %s", f))
	case report.quick:
		add_line(paint(fmt.tprintf("All %d checks passed.", report.checks), GREEN))
	case:
		add_line(paint(fmt.tprintf("All %d results within limits.", results), GREEN))
	}
	if report.quick {
		measured := results - report.checks
		note := "Quick run: %d results measured, %d over their limits (not held to them)."
		add_line(fmt.tprintf(note, measured, report.unjudged))
	}

	// The time taken, and where everything is
	minutes := int(time.duration_minutes(total))
	seconds := time.duration_seconds(total) - f64(minutes * 60)
	took := fmt.tprintf("%d phases in %dm %04.1fs.", report.ran, minutes, seconds)
	add_line(fmt.tprintf("%s The full log: %s", took, report.log_path))
}


// --- Lines ------------------------------------------------------------------------

// Whether the console gets colors: TYPO_PERF_COLOR (1 or 0) decides, else
// NO_COLOR turns them off, else a console that takes escape codes gets them
@(private = "file")
console_colors :: proc() -> bool {
	switch os.get_env("TYPO_PERF_COLOR", context.temp_allocator) {
	case "1": return true
	case "0": return false
	}
	if os.get_env("NO_COLOR", context.temp_allocator) != "" do return false
	return console_takes_colors()
}


// Into the running phase's lines and the log, or onto the console and into the
// log outside a phase
@(private = "file")
add_line :: proc(line: string) {
	to_log(strip_color(line))
	if report.in_phase {
		strings.write_string(&report.phase_text, line)
		strings.write_byte(&report.phase_text, '\n')
	} else {
		to_console(line)
	}
}


@(private = "file")
to_log :: proc(line: string) {
	if report.log == nil do return
	_, _ = os.write_string(report.log, line)
	_, _ = os.write_string(report.log, "\n")
}


@(private = "file")
to_console :: proc(line: string) {
	text := report.color ? line : strip_color(line)
	fmt.println(text)
}


// The text in a color, when the console shows colors
@(private = "file")
paint :: proc(text, color: string) -> string {
	if !report.color do return text
	return fmt.tprintf("%s%s%s", color, text, RESET)
}


// The line without its color codes (temp)
@(private = "file")
strip_color :: proc(line: string) -> string {
	if strings.index_byte(line, 0x1b) < 0 do return line

	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(line); i += 1 {
		if line[i] != 0x1b {
			strings.write_byte(&sb, line[i])
			continue
		}

		// Up to the code's final letter
		for i < len(line) && line[i] != 'm' {
			i += 1
		}
	}
	return strings.to_string(sb)
}


// A phase's name padded to the names' width (temp)
@(private = "file")
pad :: proc(name: string) -> string {
	return left(name, report.name_width)
}


// The text padded with spaces after it to `width` characters (temp)
@(private = "file")
left :: proc(text: string, width: int) -> string {
	spaces := max(width - strings.rune_count(text), 0)
	return fmt.tprintf("%s%s", text, strings.repeat(" ", spaces, context.temp_allocator))
}


// The text padded with spaces before it to `width` characters (temp)
@(private = "file")
right :: proc(text: string, width: int) -> string {
	spaces := max(width - strings.rune_count(text), 0)
	return fmt.tprintf("%s%s", strings.repeat(" ", spaces, context.temp_allocator), text)
}


// "12.3s" (temp)
@(private = "file")
seconds :: proc(secs: f64) -> string {
	return fmt.tprintf("%.1fs", secs)
}


@(private = "file")
nearest_share :: proc(n: Nearest) -> f64 {
	return n.limit > 0 ? n.value / n.limit : -1
}


// "38%  frames p95 CPU 3.04 ms (limit 8)", or "" when the phase has no limits
// or the run doesn't hold results to them (temp)
@(private = "file")
nearest_text :: proc() -> string {
	n := report.nearest
	if n.limit <= 0 || report.quick {
		return ""
	}

	share := n.value / n.limit
	unit := n.unit != "" ? fmt.tprintf(" %s", n.unit) : ""
	value := fmt.tprintf("%.4g%s (limit %.4g)", n.value, unit, n.limit)
	percent := right(fmt.tprintf("%.0f%%", share * 100), 4)
	text := fmt.tprintf("%s  %s %s", percent, n.name, value)
	switch {
	case share > 1:           return paint(text, RED)
	case share >= NEAR_SHARE: return paint(text, YELLOW)
	}
	return paint(text, DIM)
}
