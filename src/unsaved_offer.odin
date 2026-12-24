package editor

// Unsaved text a typo that is gone left copies of (unsaved_copies.odin), offered to
// the user: a project's when it opens, a file's when that opens, and at the start
// those of files that were open without a project. One question names them all.
//
// A thread looks (copies_look): it takes the copies over, so no other window offers
// them too, checks each whole, and compares it with the file, whose text may be the
// same by now. Restoring opens the files one after another and turns the text of
// each into the copy's, as one undo step, unsaved: undo brings back what was there,
// and nothing is written. The copy is then the document's own, so there is one at any
// time. Of several copies of a file (it was open in two windows) the newest is
// offered, saying so; its answer sets the older ones aside.
//
// Copies come from a file, so a bad one could end typo each time it is offered. Its
// name counts the times in a row (recovery.Name.tries), taken back once typo ran a
// while with it offered, and restored (COPIES_SETTLE); after COPY_TRIES it is kept
// aside, as a session is (restore_mark.odin). While a session is being restored
// that is what is blamed

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import sdl "../vendor/sdl3"
import "bom"
import "buffer"
import "diff"
import "localpath"
import "owned"
import "recovery"
import "textedit"


// Times in a row offering or restoring a copy ended typo before it is left out
COPY_TRIES :: 2

// How long typo runs with copies offered, or restored, before they count as good
COPIES_SETTLE :: 5 * time.Second

// When copies that couldn't be read are looked at again (another program, a backup,
// held them), and how often at most
COPIES_LOOK_AGAIN :: 30 * time.Second
@(private = "file")
LOOKS_AGAIN_MAX :: 3

// Files the question names, at most
@(private = "file")
OFFER_NAMES :: 8


// Asks for the copies typos that are gone left of a project's files, or of files
// open now, or at the start, of files that were open without a project
Copies_Look :: struct {
	root:   string,   // owned; the project's folder, "" for none
	files:  []string, // owned
	serial: u64,      // the project's (g.project.serial)
	start:  bool,
	again:  bool,     // only those that couldn't be read before
	counts: bool,     // typo ending from here on counts against the copies
}

// How a copy's file is on disk now, against the version its text comes from
Copy_Disk :: enum {
	Same,
	Changed,
	Gone,    // deleted since
	Unknown, // it can't be looked at
}

// A copy taken over
Offered :: struct {
	taken: u64,    // its number in the folder
	older: []u64,  // owned; older copies of the same file, taken over too
	path:  string, // owned
	time:  i64,    // when the copy was made (Facts.time)
	bom:   bool,
	disk:  Copy_Disk,
	tries: int,
}

Copies_Found :: struct {
	offered: []Offered,       // owned; the oldest first
	others:  []Other,         // owned
	aside:   []Aside,         // owned
	unread:  []recovery.Name, // owned; those that couldn't be read
	serial:  u64,             // Copies_Look's
}

// A copy of a project or a file that isn't open: named until the user has read so
Other :: struct {
	name:  recovery.Name,
	place: string, // owned; the project's folder or the file
}

// A copy that is never offered again, but kept
Aside :: struct {
	name: recovery.Name,
	path: string, // owned; "" if the copy doesn't tell
	why:  Aside_Why,
}

Aside_Why :: enum {
	Not_Known,
	Damaged,
	Ended_Typo, // COPY_TRIES times in a row
}

// Asks for the hunks that turn a document's text into a copy's
Copies_Compare :: struct {
	taken: u64,
	tries: int,
	text:  buffer.Snapshot, // owned
}

Copies_Compared :: struct {
	taken:   u64,
	version: u64, // of the document's text
	whole:   bool,
	base:    Disk_Seen,   // the version on disk its text comes from
	hunks:   []diff.Hunk, // owned
	data:    []u8,        // owned; the copy's text
}

// Copies that didn't end typo, those given back, those the user discarded, and
// those they were told of
Copies_Settle :: struct {
	documents: []u64, // owned
}
Copies_Give_Back :: struct {
	documents: []u64, // owned
	told:      bool,  // the user saw the question about them
}
Copies_Set_Aside :: struct {
	documents: []u64, // owned
}
Copies_Tell :: struct {
	names: []recovery.Name, // owned
}

// The question's purpose: the copies it is about
Restoring_Unsaved :: struct {
	copies: []u64, // owned
}

// The purpose of a notice about copies, told of again until it is answered
Unsaved_Told :: struct {
	names: []recovery.Name, // owned
}

Restore_Step :: enum {
	Asked,     // the question waits for an answer
	Open,      // the file is to be opened
	Loading,
	Comparing, // the looker finds what to change
}

@(private = "file")
Restore :: struct {
	using copy: Offered,
	step:       Restore_Step,
}

@(private = "file")
Settling :: struct {
	document: u64,
	at:       time.Tick,
}

Offer_State :: struct {
	started:  bool,               // looked for the start's
	serial:   u64,                // the project looked for (g.project.serial)
	keeps:    bool,
	again:    time.Tick,          // when copies are looked at again, {} for never
	agains:   int,                // how often they were
	unread:   bool,               // the user was told that some can't be read
	restores: [dynamic]Restore,   // offered or being restored, in that order
	settling: [dynamic]Settling,
}


// --- Looking for them --------------------------------------------------------------

// Per frame: looks for copies of a project or files opened since, restores what
// the user chose, and counts copies as good once they ran a while
@(private)
offers_frame :: proc() {
	offers_ask_look()
	offers_restore()
	offers_settle()
}


// Asks for the copies of what was opened. At the start only once what a crash cut
// short of saves is finished, as that changes the files copies are compared with,
// and always once the project's session is there
@(private = "file")
offers_ask_look :: proc() {
	if project_loading() || io_recovering() {
		return
	}
	o := &copies.offer
	if o.again != {} && time.tick_since(o.again) >= 0 {
		offers_look_again()
	}

	files := make([dynamic]string, context.temp_allocator)
	for d in all_documents() {
		if d.copy.looked || d.status != .Text {
			continue
		}
		d.copy.looked = true
		append(&files, d.file)
	}

	p := &g.project
	project := p.keeps && (o.serial != p.serial || !o.keeps)
	start := !o.started
	if !start && !project && len(files) == 0 {
		return
	}
	o.started, o.serial, o.keeps = true, p.serial, p.keeps
	o.agains = 0

	copies_post(.Looker, Copies_Look {
		root   = strings.clone(project ? p.root : ""),
		files  = owned.clone_all(files[:]),
		serial = p.serial,
		start  = start,
		counts = !p.marked,
	})
}


// Looks at the copies that couldn't be read before, now for all that is open
@(private = "file")
offers_look_again :: proc() {
	o := &copies.offer
	o.again = {}
	o.agains += 1

	files := make([dynamic]string, context.temp_allocator)
	for d in all_documents() {
		if d.copy.looked do append(&files, d.file)
	}
	p := &g.project
	copies_post(.Looker, Copies_Look {
		root   = strings.clone(p.keeps ? p.root : ""),
		files  = owned.clone_all(files[:]),
		serial = p.serial,
		start  = true,
		again  = true,
		counts = !p.marked,
	})
}


@(private)
copies_look_destroy :: proc(job: ^Copies_Look) {
	delete(job.root)
	delete_paths(job.files)
}


@(private)
copies_found_destroy :: proc(r: ^Copies_Found) {
	for c in r.offered do offered_free(c)
	delete(r.offered)
	for o in r.others do delete(o.place)
	delete(r.others)
	for a in r.aside do delete(a.path)
	delete(r.unread)
	delete(r.aside)
}


@(private = "file")
offered_free :: proc(c: Offered) {
	delete(c.path)
	delete(c.older)
}


@(private)
copies_compared_destroy :: proc(r: ^Copies_Compared) {
	delete(r.hunks)
	delete(r.data)
}


// On the looker's thread: takes over the copies asked for that typos that are gone
// left, then deletes those the user has known of for long enough
@(private)
copies_look :: proc(job: ^Copies_Look) {
	f := &copies.folder
	offered := make([dynamic]Offered)
	others := make([dynamic]Other)
	aside := make([dynamic]Aside)
	unread := look_unread(job)
	for files in recovery.orphans(f) {
		if sync.atomic_load(&copies.stop) do break
		if job.again && !has_document(unread, files[0]) {
			continue
		}

		facts, first, state := look_newest(files)
		if state == .Torn {
			// None is whole: said once, as a start's
			if job.start && !look_take(job, files, 0, &offered, &aside) {
				leave_unread(files[0])
			}
			continue
		}
		if state != .Whole {
			leave_unread(files[0])
			continue
		}

		if !look_wants(job, facts) {
			place := look_names(job, facts)
			name := files[first]
			if place != "" && !name.told {
				append(&others, Other{name, strings.clone(place)})
			}
			continue
		}
		if !look_take(job, files, first, &offered, &aside) {
			leave_unread(files[0])
		}
	}

	slice.sort_by(offered[:], proc(a, b: Offered) -> bool { return a.time < b.time })
	offered_join(&offered)

	if job.start && !job.again {
		look_asides(&aside)
	}
	if job.start || job.root != "" {
		recovery.expire(f, time.now())
	}

	if len(offered) + len(others) + len(aside) + len(copies.unread) == 0 {
		delete(offered)
		delete(others)
		delete(aside)
		return
	}
	copies_hand_over(Copies_Found {
		offered = offered[:],
		others  = others[:],
		aside   = aside[:],
		unread  = slice.clone(copies.unread[:]),
		serial  = job.serial,
	})
}


// Makes one of the copies of the same file, the newest with the others as its older
// ones. The oldest is first
@(private = "file")
offered_join :: proc(offered: ^[dynamic]Offered) {
	older := make([dynamic]u64, context.temp_allocator)
	#reverse for &newest, i in offered {
		if newest.taken == 0 do continue

		clear(&older)
		for &c in offered[:i] {
			if c.taken == 0 || !same_path(c.path, newest.path) {
				continue
			}
			append(&older, c.taken)
			offered_free(c)
			c = {}
		}
		if len(older) > 0 do newest.older = slice.clone(older[:])
	}
	#reverse for c, i in offered {
		if c.taken == 0 do ordered_remove(offered, i)
	}
}


// Those kept aside by a typo that ended before the user read of it
@(private = "file")
look_asides :: proc(aside: ^[dynamic]Aside) {
	f := &copies.folder
	for name in recovery.asides_not_told(f) {
		path := recovery.path_of(f.path, name)
		_, _, _, state := recovery.verify(path)
		facts, _ := recovery.read_facts(path)

		why := Aside_Why.Not_Known
		#partial switch state {
		case .Torn:  why = .Damaged
		case .Whole: if name.tries >= COPY_TRIES do why = .Ended_Typo
		}
		append(aside, Aside{name, strings.clone(facts.path), why})
	}
}


// The copies to look at again, if that is what a look is for (temp): those it can't
// read either are noted anew
@(private = "file")
look_unread :: proc(job: ^Copies_Look) -> []recovery.Name {
	if !job.again do return nil

	names := make([]recovery.Name, len(copies.unread), context.temp_allocator)
	copy(names, copies.unread[:])
	clear(&copies.unread)
	return names
}


@(private = "file")
has_document :: proc(names: []recovery.Name, name: recovery.Name) -> bool {
	for n in names {
		if recovery.same_document(n, name) do return true
	}
	return false
}


// Leaves a document's copies as they are, to be looked at later
@(private = "file")
leave_unread :: proc(name: recovery.Name) {
	if has_document(copies.unread[:], name) do return

	append(&copies.unread, name)
	log_text(fmt.tprintf("unsaved text can't be read now: %s", recovery.name_text(name)))
}


// The first of a document's copies, newest first, that isn't cut short, with its
// facts if it can be read: an older one than that isn't the user's last text. Torn
// when all are
@(private = "file")
look_newest :: proc(
	files: []recovery.Name,
) -> (
	facts: recovery.Facts,
	first: int,
	state: recovery.State,
) {
	for name, i in files {
		facts, state = recovery.read_facts(recovery.path_of(copies.folder.path, name))
		if state != .Torn do return facts, i, state
	}
	return {}, 0, .Torn
}


@(private = "file")
owned_has :: proc(paths: []string, path: string) -> bool {
	for p in paths {
		if same_path(p, path) do return true
	}
	return false
}


// Whether a copy is among those asked for, by a path that may be looked at: a
// file open already, one of the project's folder's computer or share, or at the
// start one on this computer
@(private = "file")
look_wants :: proc(job: ^Copies_Look, facts: recovery.Facts) -> bool {
	if owned_has(job.files, facts.path) do return true
	if localpath.needs_base(facts.path) do return false // typo's are full

	base: string
	switch {
	case facts.root == "":
		if !job.start || localpath.is_network(facts.path) {
			return false
		}
		base = filepath.volume_name(facts.path)
		base = strings.concatenate({base, filepath.SEPARATOR_STRING}, context.temp_allocator)
	case job.root != "" && same_path(facts.root, job.root):
		base = job.root
	case:
		return false
	}

	full, ok := localpath.resolve(base, facts.path)
	return ok && localpath.links_stay_local(base, full)
}


// What to name of a copy not offered, so the user knows of it, "" for nothing: at a
// start another project, or a file on another computer, and a file of the project's
// on another computer whenever that opens. Only a path a file can have, by how it
// reads: it isn't looked at
@(private = "file")
look_names :: proc(job: ^Copies_Look, facts: recovery.Facts) -> string {
	_, ok := localpath.resolve(filepath.dir(facts.path), facts.path)
	if !ok || localpath.needs_base(facts.path) {
		return ""
	}

	switch {
	case job.root != "" && same_path(facts.root, job.root): return facts.path
	case !job.start:                                        return ""
	case facts.root == "":                                  return facts.path
	}
	return facts.root
}


// Takes a document's newest whole copy over, from the `first` of its files on,
// newest first; those before it are cut short. One that ended typo too often is
// kept aside, and so is a damaged one with none whole before it. False when one
// can't be read now: all are left as they are
@(private = "file")
look_take :: proc(
	job: ^Copies_Look,
	files: []recovery.Name,
	first: int,
	offered: ^[dynamic]Offered,
	aside: ^[dynamic]Aside,
) -> bool {
	f := &copies.folder
	damaged: u64
	damaged_path: string
	for name, i in files[first:] {
		tries := name.tries
		taken, ok := recovery.claim(f, name, tries + (job.counts ? 1 : 0))
		if !ok {
			// Another window did, or another program holds it
			if damaged != 0 do recovery.give_back(f, damaged)
			return false
		}

		path := recovery.taken_path(f, taken)
		if tries >= COPY_TRIES {
			facts, _ := recovery.read_facts(path)
			append(aside, keep_copy_aside(facts.path, taken, .Ended_Typo))
			return true
		}

		facts, length, hash, state := recovery.verify(path)
		#partial switch state {
		case .Whole:
			// Those before it, and damaged ones after it, have nothing more
			recovery.forget(f, files[:first])
			recovery.forget(f, files[first + i + 1:])
			if damaged != 0 do recovery.drop(f, damaged)

			disk, same_text := copy_disk(facts, length, hash)
			if same_text {
				recovery.drop(f, taken)
				return true
			}
			append(offered, Offered {
				taken = taken,
				path  = strings.clone(facts.path),
				time  = facts.time,
				bom   = facts.bom,
				disk  = disk,
				tries = tries,
			})
			return true

		case .Torn:
			if damaged != 0 {
				recovery.drop(f, taken)
				continue
			}
			torn, _ := recovery.read_facts(path)
			damaged, damaged_path = taken, torn.path

		case:
			recovery.give_back(f, taken)
			if damaged != 0 do recovery.give_back(f, damaged)
			return false
		}
	}
	if damaged != 0 {
		append(aside, keep_copy_aside(damaged_path, damaged, .Damaged))
	}
	return true
}


@(private = "file")
keep_copy_aside :: proc(path: string, taken: u64, why: Aside_Why) -> Aside {
	name, _ := recovery.set_aside(&copies.folder, taken, told = false)
	kept := recovery.path_of(copies.folder.path, name)
	log_text(fmt.tprintf("the unsaved text of %s is kept in %s: %v", path, kept, why))
	return {name, strings.clone(path), why}
}


// How the file of a copy is on disk, and whether it has the copy's text, saved
// just before typo ended or since
@(private = "file")
copy_disk :: proc(facts: recovery.Facts, length: int, hash: u64) -> (disk: Copy_Disk, same: bool) {
	stamp, err := file_stamp(facts.path)
	if err == .Missing {
		return facts.gone ? .Same : .Gone, false
	}
	if err != .None do return .Unknown, false
	if stamp.size > recovery.TEXT_MAX + i64(len(bom.MARK)) {
		return .Changed, false
	}

	data, read_err := read_file_shared(facts.path)
	defer delete(data)
	if read_err != .None do return .Unknown, false

	was_same := !facts.gone && file_hash(data) == facts.hash
	text := data
	if bom.length(data) > 0 do text = data[bom.length(data):]
	same = len(text) == length && recovery.text_hash(text) == hash
	return was_same ? .Same : .Changed, same
}


// --- The question ------------------------------------------------------------------

// What the look found: asks about the copies, and says what isn't offered
@(private)
copies_found :: proc(r: ^Copies_Found) {
	o := &copies.offer
	if len(r.unread) > 0 && o.agains < LOOKS_AGAIN_MAX {
		o.again = time.tick_add(time.tick_now(), COPIES_LOOK_AGAIN)
		wake_after(u32(time.duration_milliseconds(COPIES_LOOK_AGAIN)) + 50)
	} else if len(r.unread) > 0 && !o.unread {
		o.unread = true
		unread_show(r.unread)
	}

	if r.serial != g.project.serial {
		// Another project opened meanwhile
		for c in r.offered do give_back_offered(c)
	} else if len(r.offered) > 0 {
		offer_show(r.offered)
	}

	for a in r.aside {
		why: string
		switch a.why {
		case .Not_Known:  why = "they can't be restored"
		case .Damaged:    why = "their copy is damaged"
		case .Ended_Typo: why = "typo ended unexpectedly each time they were restored"
		}

		// The name's end changes as days are counted
		message := fmt.tprintf(
			"%s has unsaved changes, but %s. For %d days they are kept in\n%s\n%s %s",
			a.path != "" ? offer_name(a.path) : "A file",
			why,
			recovery.KEPT_DAYS,
			copies.folder.path,
			"in the file whose name starts with",
			recovery.name_start(a.name),
		)
		notice_of("Unsaved changes not restored", message, {a.name})
	}
	if len(r.others) > 0 do others_show(r.others)
}


// Names the projects and files that have copies
@(private = "file")
others_show :: proc(others: []Other) {
	names := make([]recovery.Name, len(others), context.temp_allocator)
	places := make([dynamic]string, context.temp_allocator)
	lines := make([dynamic]string, context.temp_allocator)
	for o, i in others {
		names[i] = o.name
		if owned_has(places[:], o.place) do continue

		append(&places, o.place)
		append(&lines, offer_name(o.place))
	}

	message := fmt.tprintf(
		"typo closed before changes were saved in:\n\n%s\n\n%s %d days.",
		offer_list(lines[:]),
		"They are kept, and offered when you open it, for",
		recovery.KEPT_DAYS,
	)
	notice_of("There are more unsaved changes", message, names)
}


// Names the files of copies that still can't be read. Their days don't count from it:
// what they are of isn't known
@(private = "file")
unread_show :: proc(names: []recovery.Name) {
	files := make([]string, len(names), context.temp_allocator)
	for name, i in names do files[i] = recovery.name_text(name)

	message := fmt.tprintf(
		"typo closed before changes were saved, and %s:\n\n%s\n\nThey stay in\n%s\n%s",
		"these copies of them can't be read",
		offer_list(files),
		copies.folder.path,
		"and are looked at again when typo next starts.",
	)
	notice_of("There are unsaved changes", message, nil)
}


// Shows a notice about copies
@(private = "file")
notice_of :: proc(title, message: string, names: []recovery.Name) {
	purpose := Unsaved_Told{slice.clone(names)}
	dialog_show(title, message, .Alert, {{"OK", .Primary}}, 0, 0, purpose)
}


// A notice about copies was read: their days count from here
offer_told :: proc(p: Unsaved_Told) {
	copies_post(.Looker, Copies_Tell{slice.clone(p.names)})
}


@(private = "file")
offer_show :: proc(offered: []Offered) {
	o := &copies.offer
	purpose := Restoring_Unsaved{make([]u64, len(offered))}
	names := make([]string, len(offered), context.temp_allocator)
	now := time.to_unix_nanoseconds(time.now())
	for &c, i in offered {
		purpose.copies[i] = c.taken
		names[i] = offer_name(c.path, offer_note(c, now))

		append(&o.restores, Restore{copy = c})
		settle_later(c.taken)
		for older in c.older do settle_later(older)
		c = {} // the restore's
	}

	dialog_show(
		"Restore unsaved changes?",
		fmt.tprintf(
			"typo closed before these were saved:\n\n%s\n\n%s\n%s %d days in\n%s",
			offer_list(names),
			"Restored text stays unsaved: Undo brings back what was there.",
			"What you don't restore is kept for",
			recovery.KEPT_DAYS,
			copies.folder.path,
		),
		.Alert,
		{{"Restore", .Primary}, {"Discard", .Danger}, {"Not now", .Normal}},
		focus = 0,
		cancel = 2,
		purpose = purpose,
	)
}


// What the question says of a copy: when its text is from, and what matters to the
// answer (temp)
@(private = "file")
offer_note :: proc(c: Offered, now: i64) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, " (%s", copy_when(c.time, now))
	switch c.disk {
	case .Same:
	case .Changed: strings.write_string(&b, ", changed on disk since")
	case .Gone:    strings.write_string(&b, ", no longer on disk")
	case .Unknown: strings.write_string(&b, ", can't be read now")
	}
	if len(c.older) > 0 do fmt.sbprintf(&b, ", newest of %d", len(c.older) + 1)
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}


// When a copy was made (Facts.time), as short as tells it: the time alone today, the
// day too this year, else the day and year (temp)
@(private)
copy_when :: proc(at, now: i64) -> string {
	MONTHS := [12]string {
		"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
	}

	d, today: sdl.DateTime
	read := sdl.TimeToDateTime(sdl.Time(at), &d, true)
	read &&= sdl.TimeToDateTime(sdl.Time(now), &today, true)
	if !read || d.month < 1 || d.month > len(MONTHS) {
		return "time not known"
	}

	month := MONTHS[d.month - 1]
	switch {
	case d.year != today.year:
		return fmt.tprintf("%d %s %d", d.day, month, d.year)
	case d.month != today.month || d.day != today.day:
		return fmt.tprintf("%d %s %02d:%02d", d.day, month, d.hour, d.minute)
	}
	return fmt.tprintf("%02d:%02d", d.hour, d.minute)
}


// A file as the question names it, with what is said of it: in the project by its
// path there, cut to fit on a line of the dialog, or with a long note half of one
// (temp)
@(private)
offer_name :: proc(path: string, note := "") -> string {
	name := shown_text(g.project.root != "" ? relative_to_root(path) : path)
	room := dialog_message_room().width
	if room > 0 {
		room = max(room - clay_text_width(note, .Body, FONT_SIZE_SMALL), room / 2)
	}
	return strings.concatenate(
		{fitted_path(name, room, FONT_SIZE_SMALL), note},
		context.temp_allocator,
	)
}


// The names a line each, the last ones only counted when there are many (temp)
@(private = "file")
offer_list :: proc(names: []string) -> string {
	if len(names) <= OFFER_NAMES {
		return strings.join(names, "\n", context.temp_allocator)
	}

	shown := OFFER_NAMES - 1
	return fmt.tprintf(
		"%s\nand %d more",
		strings.join(names[:shown], "\n", context.temp_allocator),
		len(names) - shown,
	)
}


// The user's answer: 0 restores the copies, 1 discards them (they are kept aside
// until they expire), anything else has them offered when the project or the file
// opens again
offer_answer :: proc(p: Restoring_Unsaved, choice: int) {
	RESTORE, DISCARD :: 0, 1

	o := &copies.offer
	if choice == RESTORE {
		for taken in p.copies {
			i := restore_of(taken)
			if i < 0 do continue

			r := &o.restores[i]
			r.step = .Open
			copies_set_aside(r.older)
			delete(r.older)
			r.older = nil
		}
		wake_main_loop(nil)
		return
	}

	answered := restores_take(p.copies)
	if choice == DISCARD {
		copies_set_aside(answered)
	} else {
		copies_give_back(answered, told = true)
	}
}


// Keeps copies aside the user chose not to restore
@(private = "file")
copies_set_aside :: proc(taken: []u64) {
	if len(taken) == 0 do return
	copies_post(.Looker, Copies_Set_Aside{slice.clone(taken)})
}


// The question is gone: copies it got no answer for are given back
offer_dropped :: proc(p: Restoring_Unsaved) {
	defer delete(p.copies)
	copies_give_back(restores_take(p.copies))
}


// Takes those of the copies whose question isn't answered off the list. Returns
// them, and the older ones of the same files (temp)
@(private = "file")
restores_take :: proc(copies_of: []u64) -> []u64 {
	taken := make([dynamic]u64, context.temp_allocator)
	for c in copies_of {
		i := restore_of(c)
		if i < 0 || copies.offer.restores[i].step != .Asked {
			continue
		}
		append(&taken, c)
		append(&taken, ..copies.offer.restores[i].older)
		restore_remove(i)
	}
	return taken[:]
}


@(private = "file")
copies_give_back :: proc(taken: []u64, told := false) {
	if len(taken) == 0 do return
	copies_post(.Looker, Copies_Give_Back{slice.clone(taken), told})
}


@(private = "file")
give_back_offered :: proc(c: Offered) {
	copies_give_back({c.taken})
	copies_give_back(c.older)
}


@(private = "file")
restore_of :: proc(taken: u64) -> int {
	for r, i in copies.offer.restores {
		if r.taken == taken do return i
	}
	return -1
}


@(private = "file")
restore_remove :: proc(i: int) {
	offered_free(copies.offer.restores[i])
	ordered_remove(&copies.offer.restores, i)
}


// The project is left: what was being restored to it is given back
offers_leave :: proc() {
	#reverse for r, i in copies.offer.restores {
		if r.step == .Asked do continue // its question's
		give_back_offered(r)
		restore_remove(i)
	}
}


@(private)
offers_destroy :: proc() {
	o := &copies.offer
	for r in o.restores do offered_free(r)
	delete(o.restores)
	delete(o.settling)
	o^ = {}
}


// --- Restoring ---------------------------------------------------------------------

// Takes the next step for the copies being restored: one file at a time, as one
// opened in place of another that is still loading would close that
@(private = "file")
offers_restore :: proc() {
	// What closes files asks about the text there is: none comes under it
	if unsaved_flow_runs() do return

	index := -1
	for r, i in copies.offer.restores {
		if r.step == .Asked do continue
		index = i
		break
	}
	if index < 0 do return

	r := &copies.offer.restores[index]
	switch r.step {
	case .Asked, .Comparing:

	case .Open:
		if document_with_path(r.path) == nil do panes_open_file(r.path)
		r.step = .Loading
		wake_main_loop(nil)

	case .Loading:
		d := document_with_path(r.path)
		if d != nil && d.status == .Loading {
			return // a frame comes as it lands
		}
		if d == nil || d.status != .Text {
			restore_failed(index, "can't be opened")
			return
		}

		r.step = .Comparing
		copies_post(.Looker, Copies_Compare{r.taken, r.tries, buffer.snapshot(&d.text)})
	}
}


// A copy that can't be restored now is given back
@(private = "file")
restore_failed :: proc(index: int, why: string) {
	r := copies.offer.restores[index]
	message := fmt.tprintf(
		"%s %s. Its unsaved changes are kept, and offered when you next open it.",
		offer_name(r.path),
		why,
	)
	copies_give_back({r.taken})
	restore_remove(index)
	show_notice("Couldn't restore", message)
	wake_main_loop(nil)
}


// On the looker's thread: reads the copy, counted as ending typo until it has run a
// while, and finds what of the document it changes
@(private)
copies_compare :: proc(job: ^Copies_Compare) {
	f := &copies.folder
	recovery.count_tries(f, job.taken, job.tries + 1)

	r := Copies_Compared{taken = job.taken, version = job.text.version}
	facts: recovery.Facts
	state: recovery.State
	facts, r.data, state = recovery.read(recovery.taken_path(f, job.taken))
	if state == .Whole {
		stamp := File_Stamp{size = facts.size, mtime = facts.mtime}
		r.base = {stamp = stamp, hash = facts.hash, gone = facts.gone}

		old := buffer.snapshot_read_alloc(&job.text, 0, job.text.length, context.allocator)
		defer delete(old)
		r.hunks = diff.lines(old, r.data)
		r.whole = true
	}
	copies_hand_over(r)
}


// Turns the document's text into the copy's
@(private)
copies_compared :: proc(r: ^Copies_Compared) {
	index := restore_of(r.taken)
	if index < 0 do return

	// Closed or changed meanwhile, or files are being closed: from where it is then
	restore := &copies.offer.restores[index]
	d := document_with_path(restore.path)
	if !r.whole {
		restore_failed(index, "has a copy that can't be read")
		return
	}
	stale := d == nil || d.status != .Text || d.text.version != r.version
	if stale || unsaved_flow_runs() {
		restore.step = .Loading
		wake_main_loop(nil)
		return
	}

	apply_hunks(d.views[0], r.hunks, r.data)
	if document_gone(d) {
		d.bom = restore.bom
	} else if r.base.gone || r.base.hash != d.disk.hash {
		// Saving asks before it goes over what changed on disk since
		d.disk.base = r.base
	}

	// The copy is the document's own from here, until its next one is written
	c := &d.copy
	if document_unsaved(d) {
		if c.document == 0 do c.document = recovery.new_document(&copies.folder)
		c.kept = true
		copies_post(.Writer, Copy_Adopt{c.document, r.taken})
		settle_later(c.document)
	} else {
		copies_post(.Writer, Copy_Drop{r.taken})
	}
	restore_remove(index)
	wake_main_loop(nil)
}


// Turns the editor's text into `data` with the hunks of their diff, as one undo
// step. Carets and scroll stay where they were in the text
@(private)
apply_hunks :: proc(e: ^Editor, hunks: []diff.Hunk, data: []u8) {
	edits := make([]textedit.Text_Edit, len(hunks), context.temp_allocator)
	for h, i in hunks {
		edits[i] = {lo = h.old_lo, hi = h.old_hi, text = string(data[h.new_lo:h.new_hi])}
	}
	textedit.apply_edits(e, .Other, edits, reveal = false)
}


// --- Counting them as good ---------------------------------------------------------

@(private = "file")
settle_later :: proc(document: u64) {
	at := time.tick_add(time.tick_now(), COPIES_SETTLE)
	append(&copies.offer.settling, Settling{document, at})
	wake_after(u32(time.duration_milliseconds(COPIES_SETTLE)) + 50)
}


// Those that ran a while didn't end typo
@(private = "file")
offers_settle :: proc() {
	o := &copies.offer
	if len(o.settling) == 0 do return

	now := time.tick_now()
	documents := make([dynamic]u64)
	#reverse for s, i in o.settling {
		if time.tick_diff(s.at, now) < 0 {
			continue
		}
		append(&documents, s.document)
		ordered_remove(&o.settling, i)
	}
	if len(documents) == 0 {
		delete(documents)
		return
	}
	copies_post(.Looker, Copies_Settle{documents[:]})
}
