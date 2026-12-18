#+build windows
package savefile

import "core:fmt"
import "core:os"
import "core:testing"

import "../longpath"

// Moving never replaces what has the new name, even when it can't be looked
// at; a file and a folder take another case of their own name


@(private = "file")
move_dir :: proc(t: ^testing.T, name: string) -> string {
	base := os.temp_directory(context.temp_allocator) or_else "."
	dir, err := os.make_directory_temp(base, name, context.temp_allocator)
	testing.expect(t, err == nil, "no temp folder")
	return dir
}


@(private = "file")
text_of :: proc(path: string) -> string {
	data, _ := os.read_entire_file(longpath.utf8(path), context.temp_allocator)
	return string(data)
}


@(test)
test_move_never_replaces :: proc(t: ^testing.T) {
	dir := move_dir(t, "typo-move")
	defer os.remove_all(dir)
	a := fmt.tprintf(`%s\a.txt`, dir)
	b := fmt.tprintf(`%s\b.txt`, dir)
	_ = os.write_entire_file(a, "a's text")
	_ = os.write_entire_file(b, "b's text")

	err, _ := move(a, b)
	testing.expect_value(t, err, Move_Error.Exists)
	testing.expect_value(t, text_of(a), "a's text")
	testing.expect_value(t, text_of(b), "b's text")

	// Nor a folder
	sub := fmt.tprintf(`%s\sub`, dir)
	testing.expect_value(t, os.make_directory(sub), nil)
	err, _ = move(sub, b)
	testing.expect_value(t, err, Move_Error.Exists)
	testing.expect_value(t, text_of(b), "b's text")
}


// Here the other file's attributes and the folder's list are denied, as a
// network error would hide it: still refused
@(test)
test_move_never_replaces_unseen :: proc(t: ^testing.T) {
	dir := move_dir(t, "typo-move-unseen")
	defer os.remove_all(dir)
	a := fmt.tprintf(`%s\a.txt`, dir)
	b := fmt.tprintf(`%s\b.txt`, dir)
	_ = os.write_entire_file(a, "a's text")
	_ = os.write_entire_file(b, "b's text")

	testing.expect(t, set_access(b, "D:P(D;;0x80;;;WD)(A;;FA;;;WD)"))
	testing.expect(t, set_access(dir, "D:P(D;;0x1;;;WD)(A;OICI;FA;;;WD)"))
	testing.expect(t, !os.exists(b), "b is seen")
	err, _ := move(a, b)
	set_access(dir, "D:P(A;OICI;FA;;;WD)")
	set_access(b, "D:P(A;;FA;;;WD)")

	testing.expect_value(t, err, Move_Error.Exists)
	testing.expect_value(t, text_of(b), "b's text")
}


@(test)
test_move_changes_case :: proc(t: ^testing.T) {
	dir := move_dir(t, "typo-move-case")
	defer os.remove_all(dir)
	a := fmt.tprintf(`%s\a.txt`, dir)
	_ = os.write_entire_file(a, "a's text")

	err, problem := move(a, fmt.tprintf(`%s\A.txt`, dir))
	testing.expectf(t, err == .None, "%v: %s", err, problem)
	sub := fmt.tprintf(`%s\sub`, dir)
	testing.expect_value(t, os.make_directory(sub), nil)
	err, problem = move(sub, fmt.tprintf(`%s\SUB`, dir))
	testing.expectf(t, err == .None, "%v: %s", err, problem)

	// The names as they are now
	infos, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	names := make(map[string]bool, context.temp_allocator)
	for info in infos do names[info.name] = true
	testing.expect(t, names["A.txt"] && names["SUB"], "the case didn't change")
}
