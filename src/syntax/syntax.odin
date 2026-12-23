package syntax

import "base:runtime"
import "core:path/filepath"
import "core:strings"

import "../buffer"
import "../uitime"

// Syntax highlighting with two interchangeable backends:
//  - Tree_Sitter: a real incremental parser for languages with a grammar, used
//    for files up to TREE_SITTER_MAX_BYTES.
//  - Lexer: a line-based tokenizer that only looks at what is on screen (plus
//    sparse state checkpoints), so it works at any file size.
// Both produce one Highlight per byte of a requested range, so the renderer
// doesn't care which one ran (and LSP semantic tokens could overlay either)


Highlight :: enum u8 {
	None,
	Comment,
	Keyword,
	String,
	Escape,
	Number,
	Constant,
	Type,
	Function,
	Variable_Builtin,
	Parameter,
	Property,
	Namespace,
	Operator,
	Punctuation,
	Attribute,
	Label,
}

Language :: enum u8 {
	None,
	Odin,
	C,
	Cpp,
	JavaScript,
	TypeScript,
	Rust,
	Go,
	Java,
	CSharp,
	Python,
	Toml,
}

// Tree-sitter keeps a tree of the whole file, re-parsed after each edit (off
// the UI thread when slow); larger files use the lexer
TREE_SITTER_MAX_BYTES :: 512 << 10

Backend :: enum u8 {
	None,
	Tree_Sitter,
	Lexer,
}

Highlighter :: struct {
	lang:    Language,
	backend: Backend,
	ts:      TS_State,
	lx:      Lexer_State,
}


// --- Languages ---------------------------------------------------------------------

language_for_path :: proc(path: string) -> Language {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	switch ext {
	case ".odin":
		return .Odin
	case ".c", ".h":
		return .C
	case ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".hxx":
		return .Cpp
	case ".js", ".mjs", ".cjs", ".jsx":
		return .JavaScript
	case ".ts", ".tsx":
		return .TypeScript
	case ".rs":
		return .Rust
	case ".go":
		return .Go
	case ".java":
		return .Java
	case ".cs":
		return .CSharp
	case ".py", ".pyw", ".pyi":
		return .Python
	case ".toml":
		return .Toml
	}
	return .None
}


@(private = "file")
LANGUAGE_ALIASES := [?]struct {
	name: string,
	lang: Language,
} {
	{"javascript", .JavaScript},
	{"typescript", .TypeScript},
	{"rust", .Rust},
	{"golang", .Go},
	{"python", .Python},
	{"csharp", .CSharp},
	{"c#", .CSharp},
	{"c++", .Cpp},
}


// The language named by a code fence's info string: a name ("python") or an
// extension ("py")
language_for_name :: proc(name: string) -> Language {
	if name == "" do return .None

	for a in LANGUAGE_ALIASES {
		if strings.equal_fold(name, a.name) do return a.lang
	}

	return language_for_path(strings.concatenate({".", name}, context.temp_allocator))
}


// --- Highlighter -------------------------------------------------------------------

// Opens the highlighter for a file, parsing it with tree-sitter when the
// language has a grammar and the file is small enough. May run on any thread
// (the loader opens files): the highlighter keeps no pointer to the buffer
highlighter_open :: proc(h: ^Highlighter, b: ^buffer.Buffer, path: string) {
	highlighter_close(h)
	h.lang = language_for_path(path)
	if h.lang == .None do return

	if buffer.length(b) <= TREE_SITTER_MAX_BYTES && ts_open(&h.ts, b, h.lang) {
		h.backend = .Tree_Sitter
	} else {
		lexer_open(&h.lx, h.lang)
		h.backend = .Lexer
	}
}


highlighter_close :: proc(h: ^Highlighter) {
	switch h.backend {
	case .Tree_Sitter: ts_close(&h.ts)
	case .Lexer:       lexer_close(&h.lx)
	case .None:
	}
	h^ = {}
}


// Applies the buffer's edits since the last call (buffer.take_changes) and
// continues background work (a parse landing from another thread, lexer
// checkpoints). Call once per frame before drawing
highlighter_update :: proc(h: ^Highlighter, b: ^buffer.Buffer, changes: []buffer.Change) {
	uitime.timed(&ui_share)

	switch h.backend {
	case .Tree_Sitter:
		ts_update(&h.ts, b, changes)
	case .Lexer:
		lexer_edit(&h.lx, changes)
		lexer_catch_up(&h.lx, b)
	case .None:
	}
}


// Whether the highlighter still has background work (lexer checkpoints to
// rebuild after an edit) and wants more frames to do it in
highlighter_busy :: proc(h: ^Highlighter, b: ^buffer.Buffer) -> bool {
	return h.backend == .Lexer && lexer_behind(&h.lx, b)
}


// Fills out[i] with the highlight of byte start+i, for [start, start+len(out))
highlight_range :: proc(h: ^Highlighter, b: ^buffer.Buffer, start: int, out: []Highlight) {
	uitime.timed(&ui_share)
	for &x in out do x = .None
	if len(out) == 0 do return

	switch h.backend {
	case .Tree_Sitter: ts_highlight(&h.ts, b, start, out)
	case .Lexer:       lexer_highlight(&h.lx, b, start, out)
	case .None:
	}
}


// Fills out as highlight_range does, for what typing decides by (strings and
// comments: pairs, indentation, completion): right about them even while a
// re-parse is under way on another thread (see ts_highlight_exact)
highlight_exact :: proc(h: ^Highlighter, b: ^buffer.Buffer, start: int, out: []Highlight) {
	uitime.timed(&ui_share)
	// Asked at every caret a key types at: what each reads is let go
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for &x in out do x = .None
	if len(out) == 0 do return

	switch h.backend {
	case .Tree_Sitter: ts_highlight_exact(&h.ts, b, rules_for(h.lang), start, out)
	case .Lexer:       lexer_highlight(&h.lx, b, start, out)
	case .None:
	}
}


// Whether highlight_range colors the byte at `offset`. The lexer stops at a
// long line's cut, and past it None means "not lexed" rather than plain text
highlight_covers :: proc(h: ^Highlighter, b: ^buffer.Buffer, offset: int) -> bool {
	return h.backend != .Lexer || lexer_covers(b, offset)
}


// Maps a tree-sitter capture name to a Highlight using the longest known
// dotted prefix ("function.call" -> Function). Includes the older
// nvim-treesitter names that grammar queries still use. ok=false means the
// capture should not paint anything (e.g. @spell)
highlight_for_capture :: proc(name: string) -> (hl: Highlight, ok: bool) {
	name := name
	for {
		switch name {
		case "comment":
			return .Comment, true
		case "keyword", "conditional", "repeat", "include", "storageclass", "preproc", "exception":
			return .Keyword, true
		case "keyword.operator":
			return .Keyword, true
		case "string", "character":
			return .String, true
		case "string.escape", "escape":
			return .Escape, true
		case "number", "float":
			return .Number, true
		case "boolean", "constant", "constant.builtin":
			return .Constant, true
		case "type", "type.builtin":
			return .Type, true
		case "function", "method", "constructor":
			return .Function, true
		case "function.macro":
			return .Constant, true
		case "variable.builtin":
			return .Variable_Builtin, true
		case "variable":
			return .None, true
		case "parameter", "variable.parameter":
			return .Parameter, true
		case "field", "property", "variable.member":
			return .Property, true
		case "namespace", "module":
			return .Namespace, true
		case "operator":
			return .Operator, true
		case "punctuation":
			return .Punctuation, true
		case "attribute":
			return .Attribute, true
		case "label":
			return .Label, true
		}

		// Try the name without its last part
		dot := strings.last_index_byte(name, '.')
		if dot < 0 do return .None, false
		name = name[:dot]
	}
}
