package recovery

import "core:time"

// How long copies are kept. One goes KEPT_DAYS after the user was first told of it
// (it was offered, or named), never before: however long typo wasn't started, its
// text isn't deleted unseen.
//
// A clock can be wrong for a while, so days aren't taken from one time to another
// but counted up as typo starts: a clock set back counts nothing, and a long way
// between two starts a week, whether it is a holiday or a clock years ahead. The
// file's name holds the day last counted and how many were: its own time can be
// changed by whatever copies or restores the folder


KEPT_DAYS :: 14

// The most days counted between two starts
@(private = "file")
DAYS_BELIEVED :: 7


// Marks a copy as known to the user, from today on: one left by a typo that is
// gone, or one kept aside. The first time counts
tell :: proc(f: ^Folder, name: Name) {
	if name.told do return
	_ = move_copy(f, name, known(name, time.now()))
}


// The name of a copy the user knows of from now on
@(private)
known :: proc(name: Name, now: time.Time) -> Name {
	name := name
	name.told, name.day, name.days = true, day_of(now), 0
	return name
}


// The day of a time, since 1970
@(private)
day_of :: proc(at: time.Time) -> i64 {
	DAY :: 24 * 60 * 60
	return max(time.to_unix_seconds(at) / DAY, 0)
}


// The copies kept aside by typos that are gone whose user wasn't told (temp)
asides_not_told :: proc(f: ^Folder) -> []Name {
	names := make([dynamic]Name, context.temp_allocator)
	for name in list(f) {
		if name.aside && !name.told && gone(name.owner) {
			append(&names, name)
		}
	}
	return names[:]
}


// Counts the days since the last time for the copies the user was told of, and
// deletes those kept long enough: only files with a copy's name that are typo's by
// what is in them too, never a running typo's or a newer typo's format
expire :: proc(f: ^Folder, now: time.Time) {
	for name in list(f) {
		if !name.told || !name.aside && !gone(name.owner) {
			continue
		}

		counted := days_counted(name, day_of(now))
		if counted.days < KEPT_DAYS {
			if counted != name do _ = move_copy(f, name, counted)
			continue
		}

		path := path_of(f.path, name)
		_, state := read_facts(path)
		if state == .Whole || state == .Torn {
			_ = delete_file(path)
		}
	}
}


// A name with the days since the last time counted
@(private = "file")
days_counted :: proc(name: Name, today: i64) -> Name {
	since := clamp(today - name.day, 0, DAYS_BELIEVED)
	name := name
	name.day = today
	name.days += int(since)
	return name
}
