#+build windows
package longpath

import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:testing"

// Long paths: short ones are left as they are, long ones take the long form
// made as the system makes paths, and Win32 and core:os reach a file past
// MAX_PATH through them


// A path of exactly `length` characters (UTF-16 units): `base`, folders
// named `folder` while they fit, then a file name of x's
@(private = "file")
path_of :: proc(base, folder: string, length: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, base)
	units := strings.rune_count(base)

	// Room is kept for a separator and a name of one letter
	step := 1 + strings.rune_count(folder)
	for units + step + 2 <= length {
		strings.write_byte(&b, '\\')
		strings.write_string(&b, folder)
		units += step
	}

	strings.write_byte(&b, '\\')
	units += 1
	for ; units < length; units += 1 {
		strings.write_byte(&b, 'x')
	}
	return strings.to_string(b)
}


@(test)
test_short_paths_stay :: proc(t: ^testing.T) {
	cases := []string {
		`C:\a\b.txt`,
		`C:/a/b.txt`,
		`\\server\share\b.txt`,
		`\\?\C:\a\b.txt`,
		path_of(`C:`, "folder", LONG_FROM - 1),
	}
	for path in cases {
		testing.expectf(t, utf8(path) == path, "%s was changed to %s", path, utf8(path))
	}
}


// A long path is made absolute by the system's rules, then prefixed: a drive's
// with `\\?\`, a share's with `\\?\UNC\`
@(test)
test_long_paths_take_the_long_form :: proc(t: ^testing.T) {
	drive := path_of(`C:\base`, "folder", LONG_FROM)
	want_drive := strings.concatenate({`\\?\`, drive}, context.temp_allocator)
	testing.expect_value(t, utf8(drive), want_drive)

	share := path_of(`\\server\share`, "folder", 300)
	want_share := strings.concatenate({`\\?\UNC\`, share[2:]}, context.temp_allocator)
	testing.expect_value(t, utf8(share), want_share)

	// Forward slashes, "." and ".." aren't the long form's: they are resolved
	deep := path_of(`C:\base`, "folder", 300)
	messy, _ := strings.replace_all(deep, `\`, "/", context.temp_allocator)
	messy = strings.concatenate({messy, "/./../y"}, context.temp_allocator)
	parent := deep[:strings.last_index_byte(deep, '\\')]
	want := strings.concatenate({`\\?\`, parent, `\y`}, context.temp_allocator)
	testing.expect_value(t, utf8(messy), want)

	// One in the long form already stays
	long := utf8(drive)
	testing.expect_value(t, utf8(long), long)
}


// MAX_PATH counts UTF-16 units: a path of more bytes than LONG_FROM is short
// when its characters take fewer units
@(test)
test_length_in_utf16_units :: proc(t: ^testing.T) {
	short := path_of(`C:\base`, "é", LONG_FROM - 1)
	testing.expect(t, len(short) >= LONG_FROM, "the path isn't longer in bytes")
	testing.expect_value(t, utf8(short), short)

	back, _ := win.wstring_to_utf8(wide(short), -1, context.temp_allocator)
	testing.expect_value(t, back, short)
}


// A file past MAX_PATH is made, read and looked at through the long form, by
// core:os and by Win32
@(test)
test_real_file_past_max_path :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(base, "typo-longpath", context.temp_allocator)
	testing.expect_value(t, err, nil)
	defer os.remove_all(utf8(root))

	path := path_of(root, "a-folder-name-of-some-length", 320)
	dir := path[:strings.last_index_byte(path, '\\')]
	testing.expect_value(t, os.make_directory_all(utf8(dir)), nil)
	testing.expect_value(t, os.write_entire_file(utf8(path), "text"), nil)

	data, read_err := os.read_entire_file(utf8(path), context.temp_allocator)
	testing.expect_value(t, read_err, nil)
	testing.expect_value(t, string(data), "text")

	info: win.WIN32_FILE_ATTRIBUTE_DATA
	found := win.GetFileAttributesExW(wide(path), win.GetFileExInfoStandard, &info)
	testing.expect(t, bool(found), "GetFileAttributesExW didn't find it")
	testing.expect_value(t, info.nFileSizeLow, 4)
}
