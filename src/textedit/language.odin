package textedit

import "core:path/filepath"
import "core:strings"

import "../buffer"
import "../syntax"

// Editing by language: the bracket and quote pairs typing closes, wraps and
// deletes together, what Enter indents after, and comment tokens. The pairs
// follow Zed's `brackets` (with `autoclose_before` and `not_in`) and VS Code's
// autoClosingPairs


// A pair of brackets or quotes
Pair :: struct {
	open, close: u8,
	auto_close:  bool,   // typing `open` puts `close` after the caret
	newline:     bool,   // Enter between them puts `close` on a line of its own
	outside:     Scopes, // no auto-close where the caret is in these (Zed's not_in)
}

Scope :: enum u8 {
	String,
	Comment,
}

Scopes :: bit_set[Scope]

Language_Editing :: struct {
	pairs:            []Pair,
	// Auto-close only before whitespace, a line's end or one of these
	autoclose_before: string,
	// Words a quote may follow and still close (Python's f"", Rust's b"")
	quote_prefixes:   []string,
	line_comment:     string,
	block_comment:    [2]string, // "" if the language has none
	// A line starting with one of block_words and ending in one of indent_after
	// indents the next one (Python's "if x:"); one starting with one of
	// end_words outdents it (Python's return)
	indent_after:     string,
	block_words:      []string,
	end_words:        []string,
}

// Options the app sets from its settings
Options :: struct {
	auto_close: bool, // typing pairs: closing, typing over, wrapping, deleting
}

options := Options {
	auto_close = true,
}

@(private = "file")
AUTOCLOSE_BEFORE :: ";:.,=}])>"

// Languages with C's quotes: '…' a character, "…" a string, `…` a raw string
@(private = "file")
c_like := Language_Editing {
	pairs            = []Pair {
		{'{', '}', true, true, {}},
		{'[', ']', true, true, {}},
		{'(', ')', true, true, {}},
		{'"', '"', true, false, {.String}},
		{'\'', '\'', true, false, {.String, .Comment}},
	},
	autoclose_before = AUTOCLOSE_BEFORE,
	line_comment     = "//",
	block_comment    = {"/*", "*/"},
}

// Odin, Go, JavaScript and TypeScript: C's quotes and backquoted strings
@(private = "file")
c_like_raw := Language_Editing {
	pairs            = []Pair {
		{'{', '}', true, true, {}},
		{'[', ']', true, true, {}},
		{'(', ')', true, true, {}},
		{'"', '"', true, false, {.String}},
		{'\'', '\'', true, false, {.String, .Comment}},
		{'`', '`', true, false, {.String, .Comment}},
	},
	autoclose_before = AUTOCLOSE_BEFORE,
	line_comment     = "//",
	block_comment    = {"/*", "*/"},
}

// A quote in Rust is often a lifetime ('a), so only double quotes close
@(private = "file")
rust := Language_Editing {
	pairs            = []Pair {
		{'{', '}', true, true, {}},
		{'[', ']', true, true, {}},
		{'(', ')', true, true, {}},
		{'"', '"', true, false, {.String}},
		{'\'', '\'', false, false, {}},
	},
	autoclose_before = AUTOCLOSE_BEFORE,
	quote_prefixes   = []string{"b", "r", "br", "c", "cr"},
	line_comment     = "//",
	block_comment    = {"/*", "*/"},
}

@(private = "file")
python := Language_Editing {
	pairs            = []Pair {
		{'{', '}', true, true, {}},
		{'[', ']', true, true, {}},
		{'(', ')', true, true, {}},
		{'"', '"', true, false, {.String}},
		{'\'', '\'', true, false, {.String, .Comment}},
	},
	autoclose_before = AUTOCLOSE_BEFORE,
	quote_prefixes   = []string{"f", "r", "b", "u", "rb", "br", "fr", "rf", "t", "tr", "rt"},
	line_comment     = "#",
	indent_after     = ":",
	block_words      = []string {
		"def", "class", "if", "elif", "else", "for", "while", "try", "except", "finally",
		"with", "async", "match", "case",
	},
	end_words        = []string{"return", "pass", "break", "continue", "raise"},
}

@(private = "file")
toml := Language_Editing {
	pairs            = []Pair {
		{'{', '}', true, true, {}},
		{'[', ']', true, true, {}},
		{'"', '"', true, false, {.String}},
		{'\'', '\'', true, false, {.String, .Comment}},
	},
	autoclose_before = AUTOCLOSE_BEFORE,
	line_comment     = "#",
}

// Prose: brackets close; quotes, emphasis and code marks only wrap a selection,
// as an apostrophe or a lone * is common
@(private = "file")
markdown := Language_Editing {
	pairs            = []Pair {
		{'{', '}', true, true, {}},
		{'[', ']', true, true, {}},
		{'(', ')', true, true, {}},
		{'"', '"', false, false, {}},
		{'\'', '\'', false, false, {}},
		{'`', '`', false, false, {}},
		{'*', '*', false, false, {}},
		{'_', '_', false, false, {}},
		{'~', '~', false, false, {}},
	},
	autoclose_before = AUTOCLOSE_BEFORE,
	block_comment    = {"<!--", "-->"},
}

// Brackets close; quotes only wrap a selection
@(private = "file")
PLAIN_PAIRS :: []Pair {
	{'{', '}', true, true, {}},
	{'[', ']', true, true, {}},
	{'(', ')', true, true, {}},
	{'"', '"', false, false, {}},
	{'\'', '\'', false, false, {}},
}

@(private = "file")
plain := Language_Editing {
	pairs            = PLAIN_PAIRS,
	autoclose_before = AUTOCLOSE_BEFORE,
}


// Languages typo doesn't color, edited as plain text but for their comments
// (as VS Code's language configurations have them)
@(private = "file")
Commented :: struct {
	exts:    []string,
	editing: Language_Editing,
}

@(private = "file")
commented := [?]Commented {
	{
		// Shells, configuration and scripts that comment with #
		{".sh", ".bash", ".zsh", ".fish", ".yaml", ".yml", ".rb", ".pl", ".r", ".nim",
		 ".cmake", ".conf", ".tf", ".nix", ".dockerfile", ".gitignore", ".mk", ".jl"},
		{pairs = PLAIN_PAIRS, autoclose_before = AUTOCLOSE_BEFORE, line_comment = "#"},
	},
	{
		{".ps1", ".psm1", ".psd1"},
		{
			pairs = PLAIN_PAIRS,
			autoclose_before = AUTOCLOSE_BEFORE,
			line_comment = "#",
			block_comment = {"<#", "#>"},
		},
	},
	{
		{".lua"},
		{
			pairs = PLAIN_PAIRS,
			autoclose_before = AUTOCLOSE_BEFORE,
			line_comment = "--",
			block_comment = {"--[[", "]]"},
		},
	},
	{
		{".sql"},
		{
			pairs = PLAIN_PAIRS,
			autoclose_before = AUTOCLOSE_BEFORE,
			line_comment = "--",
			block_comment = {"/*", "*/"},
		},
	},
	{
		// C's comments
		{".zig", ".swift", ".kt", ".kts", ".dart", ".scala", ".php", ".jsonc", ".proto",
		 ".glsl", ".hlsl", ".wgsl", ".scss", ".less"},
		{
			pairs = PLAIN_PAIRS,
			autoclose_before = AUTOCLOSE_BEFORE,
			line_comment = "//",
			block_comment = {"/*", "*/"},
		},
	},
	{
		{".css"},
		{pairs = PLAIN_PAIRS, autoclose_before = AUTOCLOSE_BEFORE, block_comment = {"/*", "*/"}},
	},
	{
		{".html", ".htm", ".xml", ".svg", ".xaml", ".vue", ".svelte"},
		{
			pairs = PLAIN_PAIRS,
			autoclose_before = AUTOCLOSE_BEFORE,
			block_comment = {"<!--", "-->"},
		},
	},
}

// Files known by their name that comment with #
@(private = "file")
HASH_NAMES :: []string{"Makefile", "makefile", "Dockerfile", "CMakeLists.txt"}


// How a file is edited, by its name
editing_for_path :: proc(path: string) -> ^Language_Editing {
	ext := filepath.ext(path)
	for md in ([]string{".md", ".markdown", ".mdx"}) {
		if strings.equal_fold(ext, md) do return &markdown
	}

	// Languages known by their comments only
	for &c in commented {
		for e in c.exts {
			if strings.equal_fold(ext, e) do return &c.editing
		}
	}
	name := filepath.base(path)
	for n in HASH_NAMES {
		if name == n do return &commented[0].editing
	}

	switch syntax.language_for_path(path) {
	case .C, .Cpp, .Java, .CSharp:              return &c_like
	case .Odin, .Go, .JavaScript, .TypeScript: return &c_like_raw
	case .Rust:                                return &rust
	case .Python:                              return &python
	case .Toml:                                return &toml
	case .None:
	}
	return &plain
}


// How the view's file is edited
editing :: proc(v: ^View) -> ^Language_Editing {
	return editing_for_path(v.path)
}


// The pair `c` opens, if any
pair_opened_by :: proc(lang: ^Language_Editing, c: u8) -> (p: Pair, ok: bool) {
	for pair in lang.pairs {
		if pair.open == c do return pair, true
	}
	return {}, false
}


// The pair `c` closes, if any
pair_closed_by :: proc(lang: ^Language_Editing, c: u8) -> (p: Pair, ok: bool) {
	for pair in lang.pairs {
		if pair.close == c do return pair, true
	}
	return {}, false
}


// Whether the language's pairs other than quotes include `c` as a bracket
is_bracket :: proc(lang: ^Language_Editing, c: u8) -> bool {
	for pair in lang.pairs {
		if pair.open != pair.close && (pair.open == c || pair.close == c) {
			return true
		}
	}
	return false
}


// --- Scopes ----------------------------------------------------------------------------

// What a caret at `offset` is in, from the view's highlights: a string or a
// comment. Nothing without highlights
scopes_at :: proc(v: ^View, offset: int) -> Scopes {
	if v.highlight == nil || offset <= 0 {
		return {}
	}

	// The characters on both sides of the caret
	hl: [2]syntax.Highlight
	n := offset < buffer.length(&v.buf) ? 2 : 1
	v.highlight(v, offset - 1, hl[:n])
	before, after := hl[0], hl[1]
	if n == 1 do after = .None

	prev := buffer.byte_at(&v.buf, offset - 1)
	switch before {
	case .Comment:
		// Just after a block comment's end
		end := editing(v).block_comment[1]
		if after != .Comment && end != "" && ends_with(v, offset, end) {
			return {}
		}
		return {.Comment}

	case .String, .Escape:
		// Just after a string's closing quote
		inside := after == .String || after == .Escape
		if !inside && (prev == '"' || prev == '\'' || prev == '`') {
			return {}
		}
		return {.String}

	case .None, .Keyword, .Number, .Constant, .Type, .Function, .Variable_Builtin,
	     .Parameter, .Property, .Namespace, .Operator, .Punctuation, .Attribute, .Label:
	}
	return {}
}


// The scope a byte with highlight `h` is in
byte_scope :: proc(h: syntax.Highlight) -> Scopes {
	#partial switch h {
	case .Comment:         return {.Comment}
	case .String, .Escape: return {.String}
	}
	return {}
}


// Whether the text before `offset` ends with `s`
@(private = "file")
ends_with :: proc(v: ^View, offset: int, s: string) -> bool {
	if offset < len(s) do return false

	buf: [8]u8
	got := buffer.read(&v.buf, offset - len(s), offset, buf[:])
	return string(got) == s
}
