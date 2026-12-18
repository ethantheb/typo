#+build windows
package localpath

import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"
import "core:testing"

// Links on a path's way: their targets as reparse data holds them, then
// walks through real junctions (which need no privilege to make). Nothing
// here reaches another machine: a link to a share is refused from its data,
// never followed


@(private = "file")
VOLUME :: `Volume{12345678-1234-1234-1234-123456789abc}`


// A link's target is taken as resolve takes a path, from the link's folder
// when relative: never another machine's share, a device or an NT path the
// system's checks don't see
@(test)
test_link_targets :: proc(t: ^testing.T) {
	Case :: struct {
		data: []u8,
		want: string, // "" when refused
	}

	// On this computer
	link := `C:\docs\img.png`
	cases := []Case {
		{symlink_data(`\??\C:\pics\a.png`, false), `C:\pics\a.png`},
		{symlink_data(`..\pics\a.png`, true), `C:\pics\a.png`},
		{symlink_data(`pics\a.png`, true), `C:\docs\pics\a.png`},
		{symlink_data(`\pics\a.png`, true), `C:\pics\a.png`},
		{symlink_data(`\??\` + VOLUME + `\a.png`, false), `\\?\` + VOLUME + `\a.png`},
		{mount_point_data(`\??\D:\real`), `D:\real`},
		{mount_point_data(`\??\` + VOLUME + `\`), `\\?\` + VOLUME + `\`},

		// Another machine, a device, or around the system's checks
		{symlink_data(`\??\UNC\host\s\a.png`, false), ""},
		{symlink_data(`\??\unc\host\s\a.png`, false), ""},
		{symlink_data(`\??\UNC\host@SSL\s\a.png`, false), ""},
		{symlink_data(`\\host\s\a.png`, true), ""},
		{symlink_data(`//host/s/a.png`, true), ""},
		{symlink_data(`\??\GLOBALROOT\Device\Mup\host\s\a.png`, false), ""},
		{symlink_data(`\Device\Mup\host\s\a.png`, false), ""},
		{symlink_data(`\??\pipe\x`, false), ""},
		{symlink_data(`\??\Volume{x}\a.png`, false), ""},
		{symlink_data(`\??\` + VOLUME + `\CON`, false), ""},
		{symlink_data(`C:\pics\a.png`, false), ""},
		{symlink_data(`..\CON`, true), ""},
		{symlink_data(`C:a.png`, true), ""},
		{symlink_data(`\\?\UNC\host\s\a.png`, true), ""},
		{mount_point_data(`\??\UNC\host\s\`), ""},
	}
	for c in cases {
		expect_target(t, `C:\docs`, link, c.data, c.want)
	}

	// On the share the base is on, and no other
	shared := []Case {
		{symlink_data(`\??\UNC\nas\docs\pics\a.png`, false), `\\nas\docs\pics\a.png`},
		{symlink_data(`..\pics\a.png`, true), `\\nas\docs\pics\a.png`},
		{symlink_data(`\pics\a.png`, true), `\\nas\docs\pics\a.png`},
		{symlink_data(`\??\UNC\other\docs\a.png`, false), ""},
		{symlink_data(`\\other\docs\a.png`, true), ""},
	}
	for c in shared {
		expect_target(t, `\\nas\docs\notes`, `\\nas\docs\notes\img.png`, c.data, c.want)
	}
}


@(private = "file")
expect_target :: proc(
	t: ^testing.T,
	base, link: string,
	data: []u8,
	want: string,
	loc := #caller_location,
) {
	target, kind := parse_reparse(data)
	if !testing.expect_value(t, kind, Reparse_Kind.Link, loc = loc) do return

	full, ok := link_target(base, link, target)
	if want == "" {
		testing.expectf(t, !ok, "%q from %q: taken as %q", target.name, base, full, loc = loc)
	} else {
		testing.expectf(t, ok && full == want, "%q: %q, not %q", target.name, full, want, loc = loc)
	}
}


// Reparse data that isn't a link's stays where it is; data that names
// somewhere else in a way not known here, or doesn't hold together, is refused
@(test)
test_reparse_data_checked :: proc(t: ^testing.T) {
	CLOUD :: 0x9000_001A // a cloud file's placeholder
	GLOBAL :: 0xA000_0019 // a name surrogate typo doesn't read

	cloud := make([]u8, 16, context.temp_allocator)
	cloud[0], cloud[3] = 0x1A, 0x90
	_, kind := parse_reparse(cloud)
	testing.expect_value(t, kind, Reparse_Kind.Not_A_Link)

	global := make([]u8, 16, context.temp_allocator)
	global[0], global[3] = 0x19, 0xA0
	_, kind = parse_reparse(global)
	testing.expect_value(t, kind, Reparse_Kind.Unknown)

	// Cut short, or a name past the data's end
	whole := symlink_data(`\??\C:\a.png`, false)
	for size in ([]int{0, 7, 12, SYMLINK_CUT}) {
		_, kind = parse_reparse(whole[:size])
		testing.expectf(t, kind == .Unknown, "cut at %d: %v", size, kind)
	}
	odd := symlink_data(`\??\C:\a.png`, false)
	odd[10] = 3
	_, kind = parse_reparse(odd)
	testing.expect_value(t, kind, Reparse_Kind.Unknown)
}


// Within a symbolic link's name
@(private = "file")
SYMLINK_CUT :: 30


// Walking a path: through a local junction it goes on; a junction to a
// share, there or on a linked folder's way, is refused from its data; the
// folders base has in common with the path aren't looked at; a name that
// isn't there ends the walk
@(test)
test_links_walked :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "typo-links-*", context.allocator)
	if !testing.expect(t, err == nil) do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	// A folder with a file, and a junction to it
	real := in_dir(dir, "real")
	_ = os.make_directory(real)
	_ = os.write_entire_file(in_dir(real, "a.png"), "x")
	j := in_dir(dir, "j")
	_ = os.make_directory(j)
	if !testing.expect(t, make_junction(j, nt_path(real)), "a junction wasn't made") do return

	testing.expect(t, links_stay_local(dir, in_dir(j, "a.png")))
	testing.expect(t, links_stay_local("", in_dir(j, "a.png")))
	testing.expect(t, links_stay_local(dir, in_dir(dir, `missing\a.png`)))

	// A junction to a share, if the file system keeps one
	r := in_dir(dir, "r")
	_ = os.make_directory(r)
	if !make_junction(r, `\??\UNC\typo-test.invalid\s\`) {
		testing.fail_now(t, "no junction to a share could be made here")
	}
	testing.expect(t, !links_stay_local(dir, in_dir(r, "a.png")))
	testing.expect(t, !links_stay_local(in_dir(dir, "notes"), in_dir(r, "a.png")))
	testing.expect(t, !links_stay_local("", in_dir(r, "a.png")))

	// One in a folder a local junction leads to
	real2 := in_dir(dir, "real2")
	_ = os.make_directory(real2)
	inner := in_dir(real2, "inner")
	_ = os.make_directory(inner)
	testing.expect(t, make_junction(inner, `\??\UNC\typo-test.invalid\s\`))
	j2 := in_dir(dir, "j2")
	_ = os.make_directory(j2)
	testing.expect(t, make_junction(j2, nt_path(real2)))
	testing.expect(t, !links_stay_local(dir, in_dir(j2, `inner\a.png`)))

	// A junction whose target leads through one to a share
	j3 := in_dir(dir, "j3")
	_ = os.make_directory(j3)
	testing.expect(t, make_junction(j3, nt_path(inner)))
	testing.expect(t, !links_stay_local(dir, in_dir(j3, "a.png")))

	// The base's own folders are where the document already is
	testing.expect(t, links_stay_local(r, r))

	// A symbolic link to a share, where one can be made without privilege
	s := in_dir(dir, "s.png")
	flags := win.SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE
	target := win.utf8_to_wstring(`\\typo-test.invalid\s\a.png`, context.temp_allocator)
	made := win.CreateSymbolicLinkW(win.utf8_to_wstring(s, context.temp_allocator), target, flags)
	if !made {
		log.info("symbolic links need Developer Mode or the privilege here; skipped")
		return
	}
	testing.expect(t, !links_stay_local(dir, s))
}


@(private = "file")
in_dir :: proc(dir, name: string) -> string {
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	return path
}


// A full path as an NT path (temp)
@(private = "file")
nt_path :: proc(path: string) -> string {
	return strings.concatenate({`\??\`, path}, context.temp_allocator)
}
