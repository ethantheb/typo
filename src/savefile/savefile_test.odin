package savefile

import "core:os"
import "core:strings"
import "core:testing"

// Saving: new and existing files get their text with no temporary file left,
// a symbolic link stays a link with its target written, and a file with hard
// links is written where it is, so every name sees the text


// A fresh folder for a test (temp)
@(private = "file")
test_dir :: proc(t: ^testing.T, name: string) -> string {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, err := os.make_directory_temp(base, name, context.temp_allocator)
	testing.expect(t, err == nil, "no temp folder")
	return dir
}


@(private = "file")
read :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return string(data)
}


@(private = "file")
path_in :: proc(dir, name: string) -> string {
	path, _ := os.join_path({dir, name}, context.temp_allocator)
	return path
}


// Nothing but the files a test made is left in its folder
@(private = "file")
expect_no_temporaries :: proc(t: ^testing.T, dir: string) {
	f, err := os.open(dir)
	if err != nil do return
	defer os.close(f)

	infos, _ := os.read_dir(f, -1, context.temp_allocator)
	for info in infos {
		testing.expectf(t, !is_temporary(info.name), "left behind: %s", info.name)
	}
}


@(test)
test_save_new_and_existing :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save")
	defer os.remove_all(dir)
	path := path_in(dir, "a.txt")

	parts := [][]u8{transmute([]u8)string("one "), transmute([]u8)string("two")}
	testing.expect_value(t, save(path, parts), "")
	testing.expect_value(t, read(path), "one two")

	again := [][]u8{transmute([]u8)string("three")}
	testing.expect_value(t, save(path, again), "")
	testing.expect_value(t, read(path), "three")

	expect_no_temporaries(t, dir)
}


@(test)
test_save_through_symlink :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-link")
	defer os.remove_all(dir)
	target := path_in(dir, "target.txt")
	link := path_in(dir, "link.txt")

	_ = os.write_entire_file(target, "before")
	if os.symlink(target, link) != nil {
		// Windows lets only administrators and developer mode make links
		return
	}

	parts := [][]u8{transmute([]u8)string("after")}
	testing.expect_value(t, save(link, parts), "")
	testing.expect_value(t, read(target), "after")

	info, _ := os.lstat(link, context.temp_allocator)
	testing.expect(t, info.type == .Symlink, "the link was replaced by a file")
	expect_no_temporaries(t, dir)
}


@(test)
test_save_keeps_hard_links :: proc(t: ^testing.T) {
	dir := test_dir(t, "typo-save-hard")
	defer os.remove_all(dir)
	first := path_in(dir, "first.txt")
	second := path_in(dir, "second.txt")

	_ = os.write_entire_file(first, "before")
	if os.link(first, second) != nil do return
	testing.expect_value(t, link_count(first), 2)

	parts := [][]u8{transmute([]u8)string("after, longer than before")}
	testing.expect_value(t, save(first, parts), "")
	testing.expect_value(t, read(first), "after, longer than before")
	testing.expect_value(t, read(second), "after, longer than before")
	expect_no_temporaries(t, dir)
}


@(test)
test_temporary_names :: proc(t: ^testing.T) {
	testing.expect(t, is_temporary("C:/a/b.txt.1234-5.typo.tmp"))
	testing.expect(t, !is_temporary("C:/a/b.txt"))
	testing.expect(t, !strings.has_suffix(resolve_links("plain.txt"), ".tmp"))

	// Whose they are
	pid, ok := temporary_owner(temporary_name("b.txt"), "b.txt")
	testing.expect(t, ok && pid == os.get_pid(), "its own name isn't told")
	pid, ok = temporary_owner("b.txt.1234-5.typo.tmp", "b.txt")
	testing.expect(t, ok && pid == 1234, "an older typo's name isn't told")

	for other in ([]string{"b.txt", "a.b.txt.12-5.typo.tmp", "b.txt.x-5.typo.tmp"}) {
		_, ok = temporary_owner(other, "b.txt")
		testing.expectf(t, !ok, "%s passes for one", other)
	}
}
