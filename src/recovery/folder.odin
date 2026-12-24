package recovery

import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../longpath"
import "../savefile"

// The folder of the copies, and which of its files are this typo's: those it wrote
// and those it took over from a typo that is gone (claim: a rename, so of two
// typos only one gets it). A running typo's are never touched.
//
// Any thread but the UI's: files are renamed and deleted under the mutex, so what
// one thread knows of a file's name holds for another. A document's copies are
// written one at a time


Folder :: struct {
	path:   string, // owned
	owner:  Owner,
	number: u64,    // the last document numbered

	mutex:  sync.Mutex,
	held:   map[u64]Document, // this typo's, by the document's number
	undead: [dynamic]string,  // owned; files to delete that another program holds
	asides: [dynamic]Renaming, // copies to set aside, their files held the same way
}

@(private)
Renaming :: struct {
	from, to: Name,
}

@(private)
Document :: struct {
	files:      [dynamic]File,
	generation: u64, // the last one given: never given again, as an older file with
	                 // that name may still wait to be deleted
}

@(private)
File :: struct {
	name:  Name,
	from:  Name, // as it was when it was taken over, to be given back (`taken`)
	taken: bool,
}


folder_init :: proc(f: ^Folder, path: string) {
	f.path = strings.clone(path)
	f.owner = own()
}


folder_destroy :: proc(f: ^Folder) {
	for _, d in f.held do delete(d.files)
	delete(f.held)
	for path in f.undead do delete(path)
	delete(f.undead)
	delete(f.asides)
	delete(f.path)
	f^ = {}
}


// A number for a document whose copies are to be made
new_document :: proc(f: ^Folder) -> u64 {
	return sync.atomic_add(&f.number, 1) + 1
}


// --- This typo's copies ------------------------------------------------------------

// Writes a document's next copy, then deletes those before it. Returns why it
// couldn't, or "" (temp): the one before stays then
put :: proc(f: ^Folder, document: u64, facts: Facts, parts: [][]u8) -> (problem: string) {
	name := Name{owner = f.owner, document = document}
	if sync.guard(&f.mutex) {
		d := f.held[document]
		d.generation += 1
		name.generation = d.generation
		f.held[document] = d
	}

	path := path_of(f.path, name)
	problem = write(path, facts, parts)
	if problem != "" && make_folder(f.path) {
		problem = write(path, facts, parts)
	}
	if problem != "" do return

	sync.guard(&f.mutex)
	d := f.held[document]
	for file in d.files do remove(f, file.name)
	clear(&d.files)
	append(&d.files, File{name = name})
	f.held[document] = d
	return ""
}


// Makes the folder, for the user alone. False if it was there already, or
// can't be made
@(private = "file")
make_folder :: proc(path: string) -> bool {
	if os.is_dir(longpath.utf8(path)) do return false

	ONLY_USER :: os.Permissions{.Read_User, .Write_User, .Execute_User}
	_ = os.make_directory_all(longpath.utf8(path), ONLY_USER)
	when ODIN_OS != .Windows {
		_ = os.change_mode(path, ONLY_USER)
	}
	return os.is_dir(longpath.utf8(path))
}


// Deletes a document's copies
drop :: proc(f: ^Folder, document: u64) {
	sync.guard(&f.mutex)
	d, found := f.held[document]
	if !found do return

	for file in d.files do remove(f, file.name)
	delete(d.files)
	f.held[document] = Document{generation = d.generation}
}


// Whether files wait to be deleted or set aside, held by another program. Tries again
finish_held :: proc(f: ^Folder) -> (left: bool) {
	sync.guard(&f.mutex)
	#reverse for path, i in f.undead {
		if !delete_file(path) do continue
		delete(path)
		unordered_remove(&f.undead, i)
	}
	#reverse for r, i in f.asides {
		if !move_copy(f, r.from, r.to) {
			// Gone by itself (quarantined) there is nothing to set aside
			_, err := os.stat(longpath.utf8(path_of(f.path, r.from)), context.temp_allocator)
			if err != .Not_Exist do continue
		}
		unordered_remove(&f.asides, i)
	}
	return len(f.undead) + len(f.asides) > 0
}


// Under the mutex: deletes a file, later if another program holds it
@(private = "file")
remove :: proc(f: ^Folder, name: Name) {
	path := path_of(f.path, name)
	if !delete_file(path) do append(&f.undead, strings.clone(path))
}


// True once the file is gone
@(private)
delete_file :: proc(path: string) -> bool {
	err := os.remove(longpath.utf8(path))
	return err == nil || err == .Not_Exist
}


// --- Those of a typo that is gone --------------------------------------------------

// The copies typos that are gone left: a list for each document, its newest
// first (temp). Those kept aside aren't among them
orphans :: proc(f: ^Folder) -> [][]Name {
	left := make([dynamic]Name, context.temp_allocator)
	for name in list(f) {
		if !name.aside && gone(name.owner) {
			append(&left, name)
		}
	}
	slice.sort_by(left[:], newer_of_document)

	documents := make([dynamic][]Name, context.temp_allocator)
	for start := 0; start < len(left); {
		end := start + 1
		for end < len(left) && same_document(left[start], left[end]) {
			end += 1
		}
		append(&documents, left[start:end])
		start = end
	}
	return documents[:]
}


// Whether two copies are of the same document
same_document :: proc(a, b: Name) -> bool {
	return a.owner == b.owner && a.document == b.document
}


@(private = "file")
newer_of_document :: proc(a, b: Name) -> bool {
	switch {
	case a.owner.pid != b.owner.pid:         return a.owner.pid < b.owner.pid
	case a.owner.started != b.owner.started: return a.owner.started < b.owner.started
	case a.document != b.document:           return a.document < b.document
	}
	return a.generation > b.generation
}


// The names in the folder that are a copy's (temp)
@(private)
list :: proc(f: ^Folder) -> []Name {
	infos, err := os.read_all_directory_by_path(longpath.utf8(f.path), context.temp_allocator)
	if err != nil do return nil

	names := make([dynamic]Name, context.temp_allocator)
	for info in infos {
		if info.type != .Regular do continue
		name := name_parse(info.name) or_continue
		append(&names, name)
	}
	return names[:]
}


// Deletes copies of a typo that is gone, which a newer one of theirs replaces
forget :: proc(f: ^Folder, names: []Name) {
	sync.guard(&f.mutex)
	for name in names do remove(f, name)
}


// Takes a copy over from a typo that is gone, counting `tries`. False if another
// typo did first
claim :: proc(f: ^Folder, name: Name, tries: int) -> (document: u64, ok: bool) {
	document = new_document(f)
	mine := Name {
		owner      = f.owner,
		document   = document,
		generation = 1,
		tries      = tries,
		told       = name.told,
		day        = name.day,
		days       = name.days,
	}

	sync.guard(&f.mutex)
	if !savefile.take(path_of(f.path, name), path_of(f.path, mine)) {
		return 0, false
	}

	d := Document{generation = 1}
	append(&d.files, File{name = mine, from = name, taken = true})
	f.held[document] = d
	return document, true
}


// Counts how many times in a row a copy taken over ended typo, if this one
// does too: 0 once it didn't
count_tries :: proc(f: ^Folder, document: u64, tries: int) {
	sync.guard(&f.mutex)
	d, found := f.held[document]
	if !found do return

	for &file in d.files {
		renamed := file.name
		renamed.tries = tries
		if renamed == file.name do continue

		if move_copy(f, file.name, renamed) do file.name = renamed
	}
}


// Gives a file of the folder's another name, unless there is one with it
@(private)
move_copy :: proc(f: ^Folder, name, to: Name) -> bool {
	err, _ := savefile.move(path_of(f.path, name), path_of(f.path, to))
	return err == .None
}


// Gives a copy taken over back, under the name it had: any typo may offer it.
// `told`: the user knows of it now
give_back :: proc(f: ^Folder, document: u64, told := false) {
	sync.guard(&f.mutex)
	d, found := f.held[document]
	if !found do return

	for file in d.files {
		name := file.from
		name.tries = 0
		if told && !name.told {
			name = known(name, time.now())
		}
		_ = move_copy(f, file.name, name)
	}
	delete(d.files)
	delete_key(&f.held, document)
}


// Gives back every copy taken over that is still nobody's, and tries a last time to
// delete and set aside what other programs held: typo quits
give_back_all :: proc(f: ^Folder) {
	taken := make([dynamic]u64, context.temp_allocator)
	if sync.guard(&f.mutex) {
		for document, d in f.held {
			if len(d.files) > 0 && d.files[0].taken {
				append(&taken, document)
			}
		}
	}
	for document in taken do give_back(f, document)
	_ = finish_held(f)
}


// A copy taken over is `document`'s from here: the document has its text, and it
// goes with the document's others, or with its next copy
adopt :: proc(f: ^Folder, document, taken: u64) {
	sync.guard(&f.mutex)
	from, found := f.held[taken]
	if !found do return
	delete_key(&f.held, taken)

	d := f.held[document]
	for file in from.files {
		file := file
		file.taken = false

		// Nobody knows of it once it is the text of an open document
		mine := file.name
		mine.told, mine.day, mine.days = false, 0, 0
		if file.name.told && move_copy(f, file.name, mine) {
			file.name = mine
		}
		append(&d.files, file)
	}
	delete(from.files)
	f.held[document] = d
}


// Where a copy taken over is (temp), "" once it isn't this typo's
taken_path :: proc(f: ^Folder, document: u64) -> string {
	sync.guard(&f.mutex)
	d := f.held[document]
	return len(d.files) > 0 ? path_of(f.path, d.files[0].name) : ""
}


// Keeps a copy taken over aside, never offered again, until it expires: once it can
// be, if another program holds it. `told`: the user knows. Returns its name there
set_aside :: proc(f: ^Folder, document: u64, told: bool) -> (name: Name, ok: bool) {
	sync.guard(&f.mutex)
	d, found := f.held[document]
	if !found || len(d.files) == 0 {
		return
	}
	from := d.files[0].name
	delete(d.files)
	delete_key(&f.held, document)

	name = from
	name.aside = true
	name.told, name.day, name.days = false, 0, 0
	if told do name = known(name, time.now())
	if !move_copy(f, from, name) {
		append(&f.asides, Renaming{from, name})
	}
	return name, true
}
