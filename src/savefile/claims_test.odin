package savefile

import "core:fmt"
import "core:hash/xxhash"
import "core:math/rand"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"

// Records and saves two typos starting at once go for, here two threads, and the
// hash of a text in pieces


@(private = "file")
RACED :: 100

@(private = "file")
Racer :: struct {
	from, to: string,
	start:    ^sync.Barrier,
	taken:    bool,
}


@(private = "file")
race :: proc(t: ^testing.T) -> (both: int) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ := os.make_directory_temp(base, "typo-race", context.temp_allocator)
	defer _ = os.remove_all(dir)

	for i in 0 ..< RACED {
		from := fmt.tprintf("%s/%d.save", dir, i)
		_ = os.write_entire_file(from, "record")
		start: sync.Barrier
		sync.barrier_init(&start, 2)
		racers: [2]Racer
		threads: [2]^thread.Thread
		for &r, n in racers {
			r = {from, fmt.tprintf("%s/%d-%d.save", dir, i, n), &start, false}
			threads[n] = thread.create_and_start_with_poly_data(&r, proc(r: ^Racer) {
				sync.barrier_wait(r.start)
				r.taken = take(r.from, r.to)
			})
		}
		for th in threads {
			thread.join(th)
			thread.destroy(th)
		}
		both += int(racers[0].taken && racers[1].taken)

		// Whoever took it, one file is there
		testing.expect(t, racers[0].taken || racers[1].taken, "nobody took it")
		there := int(os.exists(racers[0].to)) + int(os.exists(racers[1].to))
		testing.expect_value(t, there, 1)
	}
	return
}


// Of two that take a record at once one gets it, as savefile.move, which opens a
// file by its name and then renames it, doesn't promise
@(test)
test_take_claims_once :: proc(t: ^testing.T) {
	testing.expect_value(t, race(t), 0)
	free_all(context.temp_allocator)
}


// Pieces of random lengths, as a text edited a lot is in
@(test)
test_hash_random_pieces :: proc(t: ^testing.T) {
	text := make([]u8, 1 << 16)
	defer delete(text)
	for &b in text do b = u8(rand.uint32())
	sizes := [?]int{8, 70, 257, 600, 5000}
	for _ in 0 ..< 1000 {
		n := rand.int_max(rand.int_max(2) == 0 ? 2000 : len(text))
		state := hash_begin()
		for at := 0; at < n; {
			most := sizes[rand.int_max(len(sizes))]
			end := min(at + rand.int_max(most) + 1, n)
			hash_add(state, text[at:end])
			at = end
		}
		if hash_end(state) != xxhash.XXH3_64_default(text[:n]) {
			testing.fail_now(t, "another hash in pieces")
		}
		free_all(context.temp_allocator)
	}
}


@(private = "file")
Recovering :: struct {
	folder: string,
	start:  ^sync.Barrier,
	told:   [dynamic]string, // the texts' files named
	lost:   int,             // records told of that aren't where recover said
}


// Two typos starting at once finish the same saves: each is told of by one
@(test)
test_two_recover_at_once :: proc(t: ^testing.T) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ := os.make_directory_temp(base, "typo-recover", context.temp_allocator)
	defer _ = os.remove_all(dir)
	defer free_all(context.temp_allocator)
	records := fmt.tprintf("%s/saves", dir)
	_ = os.make_directory_all(records)

	COUNT :: 100
	for i in 0 ..< COUNT {
		target := fmt.tprintf("%s/%d.txt", dir, i)
		tmp := fmt.tprintf("%s.1-1-%d.typo.tmp", target, i)
		_ = os.write_entire_file(target, "changed since")
		length, hash := hash_parts({transmute([]u8)string("new text")})
		_ = os.write_entire_file(tmp, "new text")
		record := fmt.tprintf(
			"typo save 2\x00%s\x00%s\x00%s\x001\x00%d\x00%d\x00end",
			target, tmp, tmp, length, hash,
		)
		_ = os.write_entire_file(fmt.tprintf("%s/2147483646-1-%d.save", records, i), record)
	}

	start: sync.Barrier
	sync.barrier_init(&start, 2)
	both: [2]Recovering
	threads: [2]^thread.Thread
	for &b, n in both {
		b = {folder = records, start = &start}
		b.told = make([dynamic]string)
		threads[n] = thread.create_and_start_with_poly_data(&b, recover_beside)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	told := len(both[0].told) + len(both[1].told)
	testing.expect(t, told >= COUNT, "the records weren't read")
	testing.expectf(t, told == COUNT, "%d saves told of %d times", COUNT, told)
	testing.expectf(t, both[0].lost + both[1].lost == 0, "%d of the records named aren't there",
		both[0].lost + both[1].lost)
	for b in both do delete(b.told)
}


@(private = "file")
recover_beside :: proc(r: ^Recovering) {
	test_journal = r.folder
	sync.barrier_wait(r.start)
	for told in recover() {
		append(&r.told, "")
		if !os.exists(told.record) do r.lost += 1
	}
	free_all(context.temp_allocator)
}


// The same for replaces that stopped half way: each file ends with its new text,
// and nobody is told it wasn't saved
@(test)
test_two_finish_replaces :: proc(t: ^testing.T) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, _ := os.make_directory_temp(base, "typo-replace", context.temp_allocator)
	defer _ = os.remove_all(dir)
	defer free_all(context.temp_allocator)
	records := fmt.tprintf("%s/saves", dir)
	_ = os.make_directory_all(records)

	COUNT :: 100
	for i in 0 ..< COUNT {
		target := fmt.tprintf("%s/%d.txt", dir, i)
		tmp := fmt.tprintf("%s.1-1-%d.typo.tmp", target, i)
		backup := fmt.tprintf("%s.1-2-%d.typo.tmp", target, i)
		_ = os.write_entire_file(backup, "old")
		length, hash := hash_parts({transmute([]u8)string("new text")})
		_ = os.write_entire_file(tmp, "new text")
		record := fmt.tprintf(
			"typo save 2\x00%s\x00%s\x00%s\x001\x00%d\x00%d\x00end",
			target, tmp, backup, length, hash,
		)
		_ = os.write_entire_file(fmt.tprintf("%s/2147483646-1-%d.save", records, i), record)
	}

	start: sync.Barrier
	sync.barrier_init(&start, 2)
	both: [2]Recovering
	threads: [2]^thread.Thread
	for &b, n in both {
		b = {folder = records, start = &start}
		b.told = make([dynamic]string)
		threads[n] = thread.create_and_start_with_poly_data(&b, recover_beside)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}

	unsaved, nowhere := 0, 0
	for i in 0 ..< COUNT {
		target := fmt.tprintf("%s/%d.txt", dir, i)
		tmp := fmt.tprintf("%s.1-1-%d.typo.tmp", target, i)
		backup := fmt.tprintf("%s.1-2-%d.typo.tmp", target, i)
		found := 0
		for path in ([]string{target, tmp, backup}) {
			text, _ := os.read_entire_file(path, context.temp_allocator)
			if string(text) != "new text" do continue
			found += 1
			if path != target do unsaved += 1
		}
		nowhere += int(found == 0)
	}
	told := len(both[0].told) + len(both[1].told)
	testing.expectf(t, nowhere == 0, "%d new texts are nowhere", nowhere)
	testing.expectf(t, unsaved == 0, "%d replaces not finished", unsaved)
	testing.expectf(t, told == 0, "%d finished saves told of as not saved", told)
	for b in both do delete(b.told)
}
