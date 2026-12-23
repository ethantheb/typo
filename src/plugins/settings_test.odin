package plugins

// A plugin's settings (typo.settings: its manifest's defaults under the
// user's [plugins.<name>] values, problems for the rest) and typo.files
// writing through an open file's editor

import "base:runtime"
import "core:strings"
import "core:testing"


@(private = "file")
SETTINGS_MANIFEST :: `name = "settings_test"
entry = "init"

[[settings]]
key = "cmd"
type = "list"
default = ["a"]

[[settings]]
key = "n"
type = "number"
default = 1

[[settings]]
key = "mode"
type = "choice"
options = ["x", "y"]
default = "x"
`

@(private = "file")
SETTINGS_SOURCE :: `
typo.send("settings", { typo.settings.cmd, typo.settings.n, typo.settings.mode })
typo.on("settings", function(s) typo.send("changed", { s.cmd, s.n, s.mode }) end)
`


// A plugin of a manifest's text and one init.lua
@(private = "file")
start_manifest :: proc(
	t: ^testing.T,
	manifest, source: string,
	caps: Capabilities = {},
) -> ^Plugin {
	context.allocator = runtime.heap_allocator()
	files := make([]runtime.Load_Directory_File, 1)
	files[0] = {name = "init.lua", data = transmute([]u8)strings.clone(source)}

	m, problem := manifest_parse(manifest)
	testing.expect_value(t, problem, "")
	m.caps = caps

	p := new(Plugin)
	p.name = strings.clone(m.name)
	p.manifest = m
	p.source = {files = files, owned = true}
	start(p)
	return p
}


@(test)
test_plugin_settings :: proc(t: ^testing.T) {
	// The user's values: one good, one of the wrong type, one not a choice,
	// one the manifest doesn't have
	set_user_settings("settings_test", `{"cmd":["b","c"],"n":"oops","mode":"z","extra":1}`)
	defer set_user_settings("settings_test", "")

	p := start_manifest(t, SETTINGS_MANIFEST, SETTINGS_SOURCE)
	defer destroy(p)

	testing.expect_value(t, expect_call(t, p, "settings"), `[["b","c"],1,"x"]`)
	problems := settings_problems(p)
	for want in ([]string {
			"plugins.settings_test.n must be a number",
			"plugins.settings_test.mode must be one of: x, y",
			"plugins.settings_test.extra isn't a setting of settings_test",
		}) {
		testing.expectf(t, strings.contains(problems, want), "%q not in %q", want, problems)
	}

	// A change: merged again, heard by the plugin, the problems gone
	post_settings(p, `{"n":5}`)
	testing.expect_value(t, expect_call(t, p, "changed"), `[["a"],5,"x"]`)
	testing.expect_value(t, settings_problems(p), "")
}


// Settings a manifest can't declare make it invalid
@(test)
test_manifest_settings_problems :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"name = \"m\"\n[[settings]]\ntype = \"string\"\n", "needs a key"},
		{"name = \"m\"\n[[settings]]\nkey = \"k\"\ntype = \"color\"\n", "unknown type"},
		{"name = \"m\"\n[[settings]]\nkey = \"k\"\ntype = \"choice\"\n", "needs options"},
		{"name = \"m\"\n[[settings]]\nkey = \"k\"\ntype = \"bool\"\ndefault = 1\n", "isn't a"},
		{"name = \"m\"\n[[settings]]\nkey = \"k\"\ntype = \"number\"\ndefault = nan\n", "isn't a"},
	}
	for c in cases {
		m, problem := manifest_parse(c[0])
		manifest_destroy(&m)
		testing.expectf(t, strings.contains(problem, c[1]), "%q: %q", c[0], problem)
	}
}


// typo.files.write to an open file: edits from its snapshot applied through
// its editor, made again once if the text changed meanwhile
@(test)
test_files_write_open_file :: proc(t: ^testing.T) {
	env.file_edits = fake_file_edits

	source := `
		local ok, err = typo.files.write("a.txt", "new")
		typo.send("wrote", { ok or false, err or "" })
	`
	p := start_test_plugin(source, {fs = .Project})
	defer destroy(p)

	// The first try finds the text changed
	call, got := next_call(t, p)
	if !testing.expect(t, got) do return
	testing.expect_value(t, call.name, "files.open")
	answer(p, call.id, true, `{"token":5,"open":true}`)
	call_free(call)

	call, got = next_call(t, p)
	if !testing.expect(t, got) do return
	testing.expect_value(t, call.json, `{"edits":77}`)
	answer(p, call.id, false, "the file changed since it was read")
	call_free(call)

	// The second goes through
	call, got = next_call(t, p)
	if !testing.expect(t, got) do return
	testing.expect_value(t, call.name, "files.open")
	answer(p, call.id, true, `{"token":5,"open":true}`)
	call_free(call)

	call, got = next_call(t, p)
	if !testing.expect(t, got) do return
	testing.expect_value(t, call.name, "files.apply")
	answer(p, call.id, true, "{}")
	call_free(call)

	testing.expect_value(t, expect_call(t, p, "wrote"), `[true,""]`)
}


@(private = "file")
fake_file_edits :: proc(p: ^Plugin, token: u64, text: string) -> (edits: u64, problem: string) {
	if token != 5 || text != "new" {
		return 0, "no such file token"
	}
	return 77, ""
}
