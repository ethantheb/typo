#+build windows
package listing

import "core:os"
import "core:strings"
import "core:testing"

import "../longpath"

// Listing folders past MAX_PATH: the tree lists one, and the finder's walk
// reaches the files in it


@(private = "file")
Found :: struct {
	paths: [dynamic]string,
}


@(private = "file")
collect :: proc(path: string, user: rawptr) -> bool {
	found := (^Found)(user)
	append(&found.paths, strings.clone(path))
	return true
}


// The paths are the test's own: walk_files frees the temp allocator
@(test)
test_list_past_max_path :: proc(t: ^testing.T) {
	base := os.temp_directory(context.temp_allocator) or_else "."
	root, err := os.make_directory_temp(base, "typo-listing-long", context.allocator)
	testing.expect_value(t, err, nil)
	defer delete(root)
	defer os.remove_all(root)

	// Folders to over 300 characters, a file at the end
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, root)
	for strings.builder_len(b) < 300 {
		strings.write_string(&b, `\a-folder-of-some-length`)
	}
	dir := strings.to_string(b)
	path := strings.concatenate({dir, `\deep.txt`})
	defer delete(path)
	testing.expect_value(t, os.make_directory_all(longpath.utf8(dir)), nil)
	testing.expect_value(t, os.write_entire_file(longpath.utf8(path), "x"), nil)

	entries, ok := read_tree_folder(dir)
	testing.expect(t, ok, "the folder wasn't listed")
	testing.expect_value(t, len(entries), 1)
	if len(entries) == 1 do testing.expect_value(t, entries[0].name, "deep.txt")

	found: Found
	defer {
		for p in found.paths do delete(p)
		delete(found.paths)
	}
	cancel := false
	walk_files(root, nil, &cancel, &found, collect)
	testing.expect_value(t, len(found.paths), 1)
	if len(found.paths) == 1 do testing.expect_value(t, found.paths[0], path)
}
