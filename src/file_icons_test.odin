package editor

import "core:strings"
import "core:testing"

import "gfx"

// Files' icons: by whole name, by what the name starts with, by extension,
// case ignored, in any folder


@(test)
test_file_icons :: proc(t: ^testing.T) {
	Case :: struct {
		path: string,
		icon: gfx.Icon,
	}
	cases := [?]Case {
		// By extension, in any folder and either separator
		{"main.odin", .File_Code},
		{"/w/src/main.odin", .File_Code},
		{"C:\\w\\build.py", .File_Code},
		{"notes.md", .File_Text},
		{"data.json", .File_Braces},
		{"run.ps1", .File_Terminal},
		{"table.csv", .File_Spreadsheet},
		{"logo.svg", .File_Image},
		{"release.tar.gz", .File_Archive},
		{"Inter.ttf", .File_Type},
		{"typo.exe", .File_Digit},
		{"fix.patch", .File_Diff},
		{"settings.toml", .File_Cog},
		{"Cargo.lock", .File_Lock},

		// Case ignored
		{"PHOTO.PNG", .File_Image},
		{"Main.ODIN", .File_Code},

		// A whole name wins over its extension
		{"package.json", .File_Box},
		{"/w/Cargo.toml", .File_Box},
		{"package-lock.json", .File_Lock},
		{"CMakeLists.txt", .File_Cog},
		{"Makefile", .File_Cog},

		// Names a prefix starts, with or without an extension
		{"Dockerfile", .File_Box},
		{"Dockerfile.dev", .File_Box},
		{"README.md", .Book_Open},
		{"readme", .Book_Open},
		{"LICENSE", .File_Badge},
		{"LICENSE-MIT.txt", .File_Badge},
		{"CHANGELOG.md", .File_Clock},
		{".env", .File_Key},
		{".env.local", .File_Key},

		// Dotfiles are configuration; anything else unknown is a plain file
		{".gitignore", .File_Cog},
		{".editorconfig", .File_Cog},
		{"notes", .File},
		{"archive.unknownext", .File},
		{"trailing.", .File},
		{"/w/folder/", .File},
	}

	for c in cases {
		got := file_icon(c.path)
		testing.expectf(t, got == c.icon, "%s: %v, wanted %v", c.path, got, c.icon)
	}

	// A name longer than the buffer is read from its end: its extension still
	// counts, but not a whole name or prefix
	x := strings.repeat("x", 300, context.temp_allocator)
	long := strings.concatenate({x, ".rs"}, context.temp_allocator)
	testing.expect_value(t, file_icon(long), gfx.Icon.File_Code)

	long_readme := strings.concatenate({"README", x, ".zip"}, context.temp_allocator)
	testing.expect_value(t, file_icon(long_readme), gfx.Icon.File_Archive)

	// Folders
	testing.expect_value(t, folder_icon(true), gfx.Icon.Folder_Open)
	testing.expect_value(t, folder_icon(false), gfx.Icon.Folder)
}
