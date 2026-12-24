package recovery

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// How long copies stay: from the first time the user is told of them, by days
// counted at each start


@(private = "file")
GONE :: Owner{pid = 2147483646, started = 0x1234}

@(private = "file")
Expiry_Test :: struct {
	dir: string,
	f:   Folder,
	now: time.Time, // the clock, as typo starts
}


@(private = "file")
expiry_begin :: proc(t: ^testing.T, e: ^Expiry_Test) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	err: os.Error
	e.dir, err = os.make_directory_temp(base, "typo-expiry", context.temp_allocator)
	testing.expect(t, err == nil, "no temp folder")
	folder_init(&e.f, e.dir)
	e.now = time.now()
}


@(private = "file")
expiry_end :: proc(e: ^Expiry_Test) {
	folder_destroy(&e.f)
	_ = os.remove_all(e.dir)
	free_all(context.temp_allocator)
}


// A copy a typo that is gone left, or another file with its name
@(private = "file")
leave :: proc(t: ^testing.T, e: ^Expiry_Test, name: Name, content := "") {
	path := path_of(e.dir, name)
	if content != "" {
		_ = os.write_entire_file(path, transmute([]u8)content)
		return
	}
	text := "text"
	facts := Facts{path = "C:/a.txt", time = 1}
	testing.expect_value(t, write(path, facts, {transmute([]u8)text}), "")
}


// Whether a copy is there, whatever its name says of its days
@(private = "file")
there :: proc(e: ^Expiry_Test, name: Name) -> bool {
	_, found := now_named(e, name)
	return found
}


@(private = "file")
now_named :: proc(e: ^Expiry_Test, name: Name) -> (now: Name, found: bool) {
	for n in list(&e.f) {
		if same_document(n, name) && n.aside == name.aside {
			return n, true
		}
	}
	return
}


// typo starts so many days later, by its clock
@(private = "file")
starts_after :: proc(e: ^Expiry_Test, days: int) {
	e.now = time.time_add(e.now, time.Duration(days) * 24 * time.Hour)
	expire(&e.f, e.now)
}


// A copy the user wasn't told of stays, whatever its age. Told of, it goes once
// KEPT_DAYS were counted from then, not before
@(test)
test_days_count_from_when_the_user_is_told :: proc(t: ^testing.T) {
	e: Expiry_Test
	expiry_begin(t, &e)
	defer expiry_end(&e)

	name := Name{owner = GONE, document = 1, generation = 1}
	leave(t, &e, name)
	long_ago := time.unix(1_000_000_000, 0)
	_ = os.change_times(path_of(e.dir, name), long_ago, long_ago)
	for _ in 0 ..< 40 do starts_after(&e, 1)
	starts_after(&e, 400)
	testing.expect(t, there(&e, name), "deleted before the user knew of it")

	e.now = time.now()
	tell(&e.f, name)
	testing.expect(t, there(&e, name))
	for day in 1 ..< KEPT_DAYS {
		starts_after(&e, 1)
		starts_after(&e, 0) // twice a day
		again, _ := now_named(&e, name)
		tell(&e.f, again) // the first time counts
		testing.expectf(t, there(&e, name), "gone after %d days", day)
	}
	starts_after(&e, 1)
	testing.expect(t, !there(&e, name), "still there")
}


// A clock years ahead for a start, or years back, deletes nothing at once; nor does a
// long time without a start, which counts a week
@(test)
test_wrong_clocks :: proc(t: ^testing.T) {
	e: Expiry_Test
	expiry_begin(t, &e)
	defer expiry_end(&e)

	name := Name{owner = GONE, document = 1, generation = 1}
	leave(t, &e, name)
	tell(&e.f, name)

	YEARS :: 5 * 365
	starts_after(&e, -YEARS)
	starts_after(&e, YEARS)
	starts_after(&e, -YEARS)
	testing.expect(t, there(&e, name), "a clock deleted it")
	for _ in 0 ..< 6 do starts_after(&e, 1)
	testing.expect(t, there(&e, name))
	starts_after(&e, 1)
	testing.expect(t, !there(&e, name))
}


// typo started now and then only: what was discarded goes after two starts a long
// time apart, as after two weeks of starts each day
@(test)
test_rare_starts :: proc(t: ^testing.T) {
	for days in ([]int{7, 8, 60}) {
		e: Expiry_Test
		expiry_begin(t, &e)
		defer expiry_end(&e)

		name := known(Name{owner = GONE, document = 1, generation = 1}, e.now)
		leave(t, &e, name)
		starts_after(&e, days)
		testing.expectf(t, there(&e, name), "gone after %d days", days)
		starts_after(&e, days)
		testing.expectf(t, !there(&e, name), "kept past %d days", 2 * days)
	}
}


// The file's own time says nothing, whatever sets it (a copy of the folder brought
// back): what was discarded isn't told of again, nor does anything go sooner or later
@(test)
test_file_times_do_not_count :: proc(t: ^testing.T) {
	e: Expiry_Test
	expiry_begin(t, &e)
	defer expiry_end(&e)

	for aside in ([]bool{false, true}) {
		e.now = time.now()
		name := known(Name{owner = GONE, document = 1, generation = 1, aside = aside}, e.now)
		leave(t, &e, name)
		for day in 0 ..< KEPT_DAYS {
			left, found := now_named(&e, name)
			testing.expectf(t, found && left.days == day, "%v on day %d", left, day)

			// Any hour of a day, and years off
			at := time.unix(day_of(e.now) * 24 * 60 * 60 + i64(day + 10) * 60 * 60, 0)
			if day % 3 == 0 do at = time.unix(1_000_000_000, 0)
			_ = os.change_times(path_of(e.dir, left), at, at)
			testing.expect_value(t, len(asides_not_told(&e.f)), 0)
			starts_after(&e, 0)
			starts_after(&e, 1)
		}
		testing.expect(t, !there(&e, name))
	}
}


// Kept aside, a copy has the same days: from the moment the user discarded it, or
// was told. One they weren't told of is found, once typo is gone
@(test)
test_asides_expire :: proc(t: ^testing.T) {
	e: Expiry_Test
	expiry_begin(t, &e)
	defer expiry_end(&e)

	names: [2]Name
	for told, i in ([]bool{true, false}) {
		name := Name{owner = GONE, document = u64(i + 1), generation = 1}
		leave(t, &e, name)
		taken, _ := claim(&e.f, name, 1)
		aside, ok := set_aside(&e.f, taken, told)
		testing.expect(t, ok && there(&e, aside), fmt.tprint(aside))
		names[i] = aside
	}
	testing.expect_value(t, len(asides_not_told(&e.f)), 0) // this typo runs

	for name, i in names {
		left := name
		left.owner = GONE
		_ = os.rename(path_of(e.dir, name), path_of(e.dir, left))
		names[i] = left
	}
	found := asides_not_told(&e.f)
	testing.expect(t, len(found) == 1 && found[0] == names[1])

	for _ in 0 ..< KEPT_DAYS do starts_after(&e, 1)
	testing.expect(t, !there(&e, names[0]), "the one discarded stays")
	testing.expect(t, there(&e, names[1]), "the one not told of went")

	e.now = time.now()
	tell(&e.f, names[1])
	testing.expect_value(t, len(asides_not_told(&e.f)), 0)
	for _ in 1 ..< KEPT_DAYS do starts_after(&e, 1)
	testing.expect(t, there(&e, names[1]))
	starts_after(&e, 1)
	testing.expect(t, !there(&e, names[1]))
}


// Only typo's own files go: by their name and what is in them, not by either alone,
// and never a running typo's
@(test)
test_only_copies_expire :: proc(t: ^testing.T) {
	e: Expiry_Test
	expiry_begin(t, &e)
	defer expiry_end(&e)

	told := known(Name{owner = GONE, generation = 1}, e.now)
	names: [5]Name
	contents := [5]string {
		"", "typo unsaved 1\x00torn", "typo unsaved 2\x00a newer typo's", "the user's own", "",
	}
	for &name, i in names {
		name = told
		name.document = u64(i + 1)
		if i == 4 do name.owner = e.f.owner
		leave(t, &e, name, contents[i])
	}
	_ = os.write_entire_file(in_folder(e.dir, "notes.unsaved"), "text")

	for _ in 0 ..= KEPT_DAYS do starts_after(&e, 1)
	for name, i in names {
		testing.expectf(t, there(&e, name) == (i >= 2), "%q: %v", contents[i], there(&e, name))
	}
	testing.expect(t, os.is_file(in_folder(e.dir, "notes.unsaved")))
}


// The user's answer gives a copy back as known, its days from the first time, and
// restored it is known to nobody
@(test)
test_told_as_given_back :: proc(t: ^testing.T) {
	e: Expiry_Test
	expiry_begin(t, &e)
	defer expiry_end(&e)

	name := Name{owner = GONE, document = 1, generation = 1}
	leave(t, &e, name)
	taken, _ := claim(&e.f, name, 1)
	give_back(&e.f, taken)
	testing.expect(t, there(&e, name), "known, though nobody answered")

	taken, _ = claim(&e.f, name, 1)
	give_back(&e.f, taken, told = true)
	name, _ = now_named(&e, name)
	testing.expect(t, name.told && name.days == 0, name_text(name))

	// Five days on, asked again
	starts_after(&e, 5)
	name, _ = now_named(&e, name)
	taken, _ = claim(&e.f, name, 1)
	testing.expect_value(t, list(&e.f)[0].days, 5) // if typo ends here
	give_back(&e.f, taken, told = true)
	name, _ = now_named(&e, name)
	testing.expect_value(t, name.days, 5)

	taken, _ = claim(&e.f, name, 1)
	document := new_document(&e.f)
	adopt(&e.f, document, taken)
	infos, _ := os.read_all_directory_by_path(e.dir, context.temp_allocator)
	mine, ok := name_parse(infos[0].name)
	testing.expect(t, ok && !mine.told && len(infos) == 1)
}
