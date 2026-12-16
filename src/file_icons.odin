package editor

import "base:runtime"
import "core:strings"

import "gfx"

// The icons files and folders show in the sidebar, the finder and the panes'
// headers: Lucide's file glyphs (assets/fonts/lucide.ttf), monochrome as the
// rest of typo's icons, picked by the file's name or extension, as Material
// Icon Theme picks them. FILE_ICONS is the table; an icon theme could put its
// own in its place (file_icons_set)


// The files an icon is for, all lowercase:
//  - names: whole names (package.json)
//  - stems: documents named so, alone, after a dash, or with a document's
//    extension (README, readme.md, LICENSE-MIT, CHANGELOG.txt)
//  - families: names that are it, or it and a dot or dash and anything
//    (Dockerfile.dev, docker-compose.prod.yml, .env.local)
//  - extensions, without their dot
// A whole name wins over anything; a code extension (code_icon) wins over
// stems and families, so license.ts and dockerfile_lint.py are code
File_Icon_Rule :: struct {
	icon:       gfx.Icon,
	names:      []string,
	stems:      []string,
	families:   []string,
	extensions: []string,
}


// A file's icon when no rule names it; a dotfile's (.gitignore, .npmrc) is
// configuration's
FILE_ICON_DEFAULT :: gfx.Icon.File
DOTFILE_ICON      :: gfx.Icon.File_Sliders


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
		families = {"dockerfile", "containerfile", "docker-compose"},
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
		icon = .File_Sliders, // building and tools' settings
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
		families = {".env"},
		extensions = {
			"env", "pem", "key", "crt", "cer", "der", "csr", "p12", "pfx", "pub", "gpg",
			"asc", "jks", "keystore", "kdbx",
		},
	},
	{
		icon = .File_Question,
		stems = {"readme"},
	},
	{
		icon = .File_Badge,
		stems = {"license", "licence", "copying", "unlicense", "notice", "copyright"},
	},
	{
		icon = .File_Clock,
		stems = {"changelog", "changes", "history"},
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
		icon = .File_Sheet,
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


// The extensions a document named by a stem may have
@(private = "file")
DOCUMENT_EXTENSIONS := [?]string {
	"md", "markdown", "mdown", "mkd", "txt", "text", "rst", "adoc", "asciidoc", "org", "rdoc",
}

// FILE_ICONS as maps and lists, lowercase keys: built at startup, never changed
// after
@(private = "file")
File_Icons :: struct {
	names:      map[string]gfx.Icon,
	stems:      [dynamic]File_Start,
	families:   [dynamic]File_Start,
	extensions: map[string]gfx.Icon,
}

// A stem or family and its icon
@(private = "file")
File_Start :: struct {
	start: string,
	icon:  gfx.Icon,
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


// Puts `rules` in effect: a name, stem or family in two rules is the first's,
// an extension too
file_icons_set :: proc(rules: []File_Icon_Rule) {
	file_icons_clear()

	for rule in rules {
		for name in rule.names {
			if name not_in icons.names {
				icons.names[name] = rule.icon
			}
		}
		for stem in rule.stems {
			append(&icons.stems, File_Start{stem, rule.icon})
		}
		for family in rule.families {
			append(&icons.families, File_Start{family, rule.icon})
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
	delete(icons.stems)
	delete(icons.families)
	delete(icons.extensions)
	icons = {}
}


// A file's icon, by its name (the last part of `path`), case ignored: a whole
// name, a code extension, a stem or family, then any extension
file_icon :: proc(path: string) -> gfx.Icon {
	buf: [128]u8
	name, whole := lower_name(path, buf[:])

	if whole {
		icon, named := icons.names[name]
		if named do return icon
	}

	// Its extension; code's wins over the name's start
	dot := strings.last_index_byte(name, '.')
	ext := dot > 0 ? name[dot + 1:] : ""
	by_ext, known := icons.extensions[ext]
	if known && code_icon(by_ext) {
		return by_ext
	}

	// What the name starts with
	if whole {
		for s in icons.stems {
			if is_stem(name, s.start, ext) do return s.icon
		}
		for f in icons.families {
			if is_family(name, f.start) do return f.icon
		}
	}

	// Else the extension; a dotfile without one is configuration
	if known do return by_ext
	if dot == 0 && whole {
		return DOTFILE_ICON
	}
	return FILE_ICON_DEFAULT
}


// Whether an extension's icon says code (a script too), which a name's start
// doesn't override
@(private = "file")
code_icon :: proc(icon: gfx.Icon) -> bool {
	return icon == .File_Code || icon == .File_Terminal
}


// Whether `name` is a document named `stem`: the stem alone, after a dash with
// no extension (license-mit), or followed by a dot or dash and ending in a
// document's extension (readme.md, readme.zh-cn.md, license-apache.txt)
@(private = "file")
is_stem :: proc(name, stem, ext: string) -> bool {
	if name == stem do return true
	if !strings.has_prefix(name, stem) do return false

	rest := name[len(stem):]
	if rest[0] != '.' && rest[0] != '-' {
		return false
	}
	if rest[0] == '-' && strings.index_byte(rest, '.') < 0 {
		return true
	}

	for doc in DOCUMENT_EXTENSIONS {
		if ext == doc do return true
	}
	return false
}


// Whether `name` is `family`, or it and a dot or a dash and anything
@(private = "file")
is_family :: proc(name, family: string) -> bool {
	if name == family do return true
	if !strings.has_prefix(name, family) do return false

	next := name[len(family)]
	return next == '.' || next == '-'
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
