package editor

import "base:runtime"
import "core:strings"

import "gfx"

// The icons files and folders show in the sidebar, the finder and the panes'
// headers: Lucide's file glyphs (assets/fonts/lucide.ttf), monochrome as the
// rest of typo's icons, picked by the file's name or extension. FILE_ICONS is
// the table; an icon theme could put its own in its place (file_icons_set)


// The files an icon is for: whole names, names a prefix starts (README.md,
// LICENSE-MIT, .env.local) and extensions, all lowercase, extensions without
// their dot
File_Icon_Rule :: struct {
	icon:       gfx.Icon,
	names:      []string,
	prefixes:   []string,
	extensions: []string,
}


// A file's icon when no rule names it; a dotfile's (.gitignore, .npmrc) is
// configuration's
FILE_ICON_DEFAULT :: gfx.Icon.File
DOTFILE_ICON      :: gfx.Icon.File_Cog


FILE_ICONS := [?]File_Icon_Rule {
	// Names first: they win over the extension (package.json isn't any JSON)
	{
		icon = .File_Box, // packages and container images
		names = {
			"package.json", "cargo.toml", "go.mod", "go.work", "pyproject.toml",
			"pipfile", "gemfile", "composer.json", "pubspec.yaml", "deno.json",
			"deno.jsonc", "build.zig.zon", "vcpkg.json", "pom.xml", "build.gradle",
			"build.gradle.kts", "settings.gradle", "mix.exs", "compose.yaml",
			"compose.yml",
		},
		prefixes = {"dockerfile", "containerfile", "docker-compose"},
		extensions = {"dockerfile", "containerfile", "nuspec", "gemspec"},
	},
	{
		icon = .File_Lock,
		names = {
			"package-lock.json", "pnpm-lock.yaml", "go.sum", "npm-shrinkwrap.json",
		},
		extensions = {"lock", "lockb"},
	},
	{
		icon = .File_Cog, // building and tools' settings
		names = {
			"makefile", "gnumakefile", "justfile", "cmakelists.txt", "build.ninja",
			"meson.build", "meson_options.txt", "rakefile", "build", "build.bazel",
			"workspace", "workspace.bazel", "module.bazel", "sconstruct", "taskfile.yml",
			"procfile", "vagrantfile", "brewfile",
		},
		extensions = {
			"toml", "yaml", "yml", "ini", "cfg", "conf", "config", "properties",
			"editorconfig", "cmake", "mk", "mak", "ninja", "plist", "reg", "desktop",
			"service", "sln", "csproj", "fsproj", "vbproj", "vcxproj", "filters",
			"props", "targets", "xcconfig", "gradle", "bazel", "bzl",
		},
	},
	{
		icon = .File_Key, // secrets, keys and certificates
		prefixes = {".env"},
		extensions = {
			"env", "pem", "key", "crt", "cer", "der", "csr", "p12", "pfx", "pub", "gpg",
			"asc", "jks", "keystore", "kdbx",
		},
	},
	{
		icon = .Book_Open,
		prefixes = {"readme"},
	},
	{
		icon = .File_Badge,
		prefixes = {"license", "licence", "copying", "unlicense", "notice"},
	},
	{
		icon = .File_Clock,
		prefixes = {"changelog", "changes.", "history."},
	},

	// Then extensions
	{
		icon = .File_Code,
		extensions = {
			"odin", "c", "h", "cc", "cpp", "cxx", "c++", "hpp", "hh", "hxx", "h++",
			"inl", "ipp", "m", "mm", "rs", "go", "py", "pyi", "pyw", "pyx", "js", "mjs",
			"cjs", "jsx", "ts", "mts", "cts", "tsx", "java", "kt", "kts", "scala", "sc",
			"groovy", "cs", "fs", "fsi", "fsx", "vb", "swift", "dart", "rb", "erb",
			"php", "pl", "pm", "lua", "luau", "zig", "nim", "v", "vala", "d", "hs",
			"lhs", "ml", "mli", "ex", "exs", "erl", "hrl", "clj", "cljs", "cljc", "edn",
			"elm", "jl", "r", "rkt", "scm", "ss", "lisp", "lsp", "el", "fnl", "gleam",
			"html", "htm", "xhtml", "xml", "xsl", "xslt", "xsd", "svelte", "vue",
			"astro", "css", "scss", "sass", "less", "styl", "sql", "graphql", "gql",
			"proto", "wgsl", "glsl", "hlsl", "vert", "frag", "geom", "comp", "metal",
			"cu", "cuh", "asm", "s", "wat", "wast", "tf", "hcl", "nix", "gd",
			"gdshader", "sol", "vhd", "vhdl", "sv", "svh", "ada", "adb", "ads", "f",
			"f90", "f95", "for", "pas", "pp", "cob", "cbl", "tcl", "awk", "ipynb",
			"hx", "cr", "purs", "re", "res", "rei", "mojo", "typ", "jinja", "j2",
			"hbs", "mustache", "liquid", "twig", "ejs", "pug", "haml", "slim", "razor",
			"cshtml", "jsonnet", "libsonnet", "dhall", "cue", "rego",
		},
	},
	{
		icon = .File_Terminal,
		extensions = {
			"sh", "bash", "zsh", "fish", "ksh", "csh", "tcsh", "ps1", "psm1", "psd1",
			"bat", "cmd", "nu", "command",
		},
	},
	{
		icon = .File_Braces,
		extensions = {"json", "jsonc", "json5", "jsonl", "ndjson", "geojson", "webmanifest", "har"},
	},
	{
		icon = .File_Text,
		extensions = {
			"txt", "text", "md", "markdown", "mdx", "mkd", "rst", "adoc", "asciidoc",
			"org", "tex", "latex", "ltx", "bib", "rtf", "pdf", "doc", "docx", "odt",
			"pages", "epub", "log", "nfo", "srt", "vtt", "man",
		},
	},
	{
		icon = .File_Spreadsheet,
		extensions = {"csv", "tsv", "xls", "xlsx", "xlsm", "ods", "numbers"},
	},
	{
		icon = .File_Image,
		extensions = {
			"png", "jpg", "jpeg", "jpe", "jfif", "gif", "bmp", "webp", "ico", "icns",
			"cur", "svg", "svgz", "tif", "tiff", "avif", "heic", "heif", "jxl", "psd",
			"xcf", "kra", "raw", "cr2", "nef", "dng", "tga", "dds", "exr", "hdr", "qoi",
			"ppm", "pgm", "pbm", "eps", "ai", "fig", "sketch",
		},
	},
	{
		icon = .File_Archive,
		extensions = {
			"zip", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "7z", "rar",
			"zst", "tzst", "lz", "lzma", "lz4", "z", "cab", "jar", "war", "ear", "whl",
			"egg", "nupkg", "vsix", "deb", "rpm", "apk", "aab", "ipa", "dmg", "iso",
			"img", "crate", "gem", "pak",
		},
	},
	{
		icon = .File_Music,
		extensions = {
			"mp3", "wav", "flac", "ogg", "oga", "opus", "m4a", "aac", "aif", "aiff",
			"wma", "mid", "midi", "alac", "ape",
		},
	},
	{
		icon = .File_Video,
		extensions = {
			"mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg",
			"3gp", "ogv",
		},
	},
	{
		icon = .File_Type, // fonts
		extensions = {"ttf", "otf", "ttc", "otc", "woff", "woff2", "fon", "fnt", "pfb", "pfm"},
	},
	{
		icon = .File_Digit, // binaries and data
		extensions = {
			"exe", "dll", "so", "dylib", "o", "a", "lib", "pdb", "ilk", "exp", "bin",
			"dat", "wasm", "class", "pyc", "pyo", "pyd", "elf", "msi", "sys", "db",
			"sqlite", "sqlite3", "db3", "mdb", "accdb", "parquet", "arrow", "feather",
			"avro", "orc", "npy", "npz", "pkl", "pickle", "h5", "hdf5", "onnx", "pt",
			"pth", "safetensors", "gguf", "dmp",
		},
	},
	{
		icon = .File_Diff,
		extensions = {"diff", "patch", "rej", "orig"},
	},
}


// FILE_ICONS as maps, lowercase keys: built at startup, never changed after
@(private = "file")
File_Icons :: struct {
	names:      map[string]gfx.Icon,
	prefixes:   [dynamic]File_Prefix,
	extensions: map[string]gfx.Icon,
}

@(private = "file")
File_Prefix :: struct {
	prefix: string,
	icon:   gfx.Icon,
}

@(private = "file")
icons: File_Icons


@(init, private = "file")
file_icons_init :: proc "contextless" () {
	context = runtime.default_context()
	file_icons_set(FILE_ICONS[:])
}


@(fini, private = "file")
file_icons_fini :: proc "contextless" () {
	context = runtime.default_context()
	file_icons_clear()
}


// Puts `rules` in effect: a name or prefix in two rules is the first's, an
// extension too
file_icons_set :: proc(rules: []File_Icon_Rule) {
	file_icons_clear()

	for rule in rules {
		for name in rule.names {
			if name not_in icons.names {
				icons.names[name] = rule.icon
			}
		}
		for prefix in rule.prefixes {
			append(&icons.prefixes, File_Prefix{prefix, rule.icon})
		}
		for ext in rule.extensions {
			if ext not_in icons.extensions {
				icons.extensions[ext] = rule.icon
			}
		}
	}
}


@(private = "file")
file_icons_clear :: proc() {
	delete(icons.names)
	delete(icons.prefixes)
	delete(icons.extensions)
	icons = {}
}


// A file's icon, by its name (the last part of `path`): a whole name, then a
// prefix, then its extension, case ignored
file_icon :: proc(path: string) -> gfx.Icon {
	buf: [128]u8
	name, whole := lower_name(path, buf[:])

	// By name, then by what it starts with
	if whole {
		icon, named := icons.names[name]
		if named do return icon

		for p in icons.prefixes {
			if strings.has_prefix(name, p.prefix) do return p.icon
		}
	}

	// By extension; a dotfile without one is configuration
	dot := strings.last_index_byte(name, '.')
	if dot > 0 {
		icon, known := icons.extensions[name[dot + 1:]]
		if known do return icon
	}
	if dot == 0 && whole {
		return DOTFILE_ICON
	}
	return FILE_ICON_DEFAULT
}


// The last part of a path in ASCII lowercase, in `buf`: all of it (`whole`),
// or as much of its end as fits
@(private = "file")
lower_name :: proc(path: string, buf: []u8) -> (name: string, whole: bool) {
	cut := strings.last_index_any(path, "/\\")
	full := path[cut + 1:]
	start := max(len(full) - len(buf), 0)

	lower := buf[:len(full) - start]
	for &c, i in lower {
		c = full[start + i]
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
	}
	return string(lower), start == 0
}


// A folder's icon, open while it shows its contents
folder_icon :: proc(expanded: bool) -> gfx.Icon {
	return expanded ? .Folder_Open : .Folder
}
