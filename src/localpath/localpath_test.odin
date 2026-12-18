package localpath

import "core:testing"

// Every way a path written in a document or a plugin's argument could reach
// another machine or a device is refused; local paths, and paths on the share
// a document is on, are taken. Strings only: nothing here asks the system


@(test)
test_refuses_other_machines_and_devices :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	refused := []string {
		// Another machine, any slashes, WebDAV
		`\\host\share\a.png`,
		`//host/share/a.png`,
		`/\host\share\a.png`,
		`\/host/share/a.png`,
		`\\host@SSL\share\a.png`,
		`\\host@SSL@8443\DavWWWRoot\a.png`,
		`\\host\share`,
		`\\host`,
		`\\`,
		`\\\share\a.png`,
		`\\127.0.0.1\c$\a.png`,

		// Device paths, which go around the system's checks of a path
		`\\?\UNC\host\share\a.png`,
		`//?/UNC/host/share/a.png`,
		`\\?\C:\a.png`,
		`\??\UNC\host\share\a.png`,
		`/??/UNC/host/share/a.png`,
		`\\.\pipe\x`,
		`//./pipe/x`,
		`\\.\C:\a.png`,
		`\\.\GLOBALROOT\Device\Mup\host\share\a.png`,

		// Devices by name, in any folder, case or extension
		`CON`,
		`con`,
		`nul.png`,
		`sub\NUL`,
		`C:\docs\aux.md`,
		`COM1`,
		`lpt9.txt`,
		`COM¹`,
		`CON .png`,
		`CONIN$`,
		`conout$`,
		`img/PRN.jpg`,

		// A drive's own current folder, a file's stream, characters no name has
		`C:a.png`,
		`C:`,
		`a.png:stream`,
		`a.png::$DATA`,
		`a?.png`,
		`a*.png`,
		`a|b.png`,
		`<a>.png`,
		`"a".png`,
		"a\x00.png",
		"a\x01.png",
		``,
	}
	bases := []string{`C:\docs`, `\\nas\docs\notes`, ``}
	for base in bases {
		for path in refused {
			full, ok := resolve(base, path)
			testing.expectf(t, !ok, "%q in %q: taken as %q", path, base, full)
		}
	}
}


@(test)
test_takes_local_paths :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	Case :: struct {
		base, path, full: string,
	}
	cases := []Case {
		// Relative to the folder, from the root of its drive, or absolute
		{`C:\docs`, `a.png`, `C:\docs\a.png`},
		{`C:\docs`, `img/a b.png`, `C:\docs\img\a b.png`},
		{`C:\docs`, `../a.png`, `C:\a.png`},
		{`C:\docs`, `../../../a.png`, `C:\a.png`},
		{`C:\docs`, `/img/a.png`, `C:\img\a.png`},
		{`C:\docs`, `\img\a.png`, `C:\img\a.png`},
		{`C:\docs`, `D:\pics\a.png`, `D:\pics\a.png`},
		{`C:\docs`, `d:/pics/a.png`, `d:\pics\a.png`},
		{``, `D:\pics\a.png`, `D:\pics\a.png`},

		// Names that only start like a device's
		{`C:\docs`, `console.png`, `C:\docs\console.png`},
		{`C:\docs`, `COM10.png`, `C:\docs\COM10.png`},
		{`C:\docs`, `nullable/a.png`, `C:\docs\nullable\a.png`},
	}
	for c in cases {
		full, ok := resolve(c.base, c.path)
		testing.expectf(t, ok && full == c.full, "%q in %q: %q, %v", c.path, c.base, full, ok)
	}

	// No folder to be relative to
	_, ok := resolve(``, `a.png`)
	testing.expect(t, !ok, "a relative path without a base")
	_, ok = resolve(`docs`, `a.png`)
	testing.expect(t, !ok, "a relative path in a relative base")
}


// A document on a share reaches that share, by any path; never another
@(test)
test_takes_the_base_share :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows do return

	Case :: struct {
		path, full: string,
	}
	base := `\\nas\docs\notes`
	taken := []Case {
		{`a.png`, `\\nas\docs\notes\a.png`},
		{`../a.png`, `\\nas\docs\a.png`},
		{`../../../../a.png`, `\\nas\docs\a.png`},
		{`/img/a.png`, `\\nas\docs\img\a.png`},
		{`\\nas\docs\b.png`, `\\nas\docs\b.png`},
		{`//nas/docs/b.png`, `\\nas\docs\b.png`},
		{`\\NAS\Docs\b.png`, `\\NAS\Docs\b.png`},
		{`\\nas\docs\..\..\other\b.png`, `\\nas\docs\other\b.png`},
		{`C:\pics\a.png`, `C:\pics\a.png`},
	}
	for c in taken {
		full, ok := resolve(base, c.path)
		testing.expectf(t, ok && full == c.full, "%q: %q, %v", c.path, full, ok)
	}

	refused := []string {
		`\\nas\other\b.png`,
		`\\nas\docs2\b.png`,
		`\\nas.\docs\b.png`,
		`\\evil\docs\b.png`,
		`\\nas@SSL\docs\b.png`,
		`\\?\UNC\nas\docs\b.png`,
	}
	for path in refused {
		full, ok := resolve(base, path)
		testing.expectf(t, !ok, "%q: taken as %q", path, full)
	}

	// The share itself, written with forward slashes
	full, ok := resolve(`//nas/docs`, `a.png`)
	testing.expectf(t, ok && full == `\\nas\docs\a.png`, "%q, %v", full, ok)
}


@(test)
test_is_network :: proc(t: ^testing.T) {
	for path in ([]string{`\\h\s`, `//h/s`, `/\h`, `\/h`, `\\?\C:\x`, `\\.\pipe\x`}) {
		testing.expectf(t, is_network(path), "%q", path)
	}
	for path in ([]string{`\h\s`, `/h/s`, `C:\x`, `x`, ``, `\`}) {
		testing.expectf(t, !is_network(path), "%q", path)
	}
}
