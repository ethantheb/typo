package plugins

// Markdown for plugins' trees (`ui.markdown`), cut into blocks on the plugin's
// thread as hover cuts servers' text (lsp_hover.odin's markdown_blocks):
// paragraphs, headings, list items with their bullet or number, quotes, rules,
// tables and fenced code (highlighted by its fence's language). Inline
// Markdown is read by typo's own parser (package markdown): its markers go,
// and what they mark (strong, emphasis, strikethrough, code, links) becomes
// spans of the text, drawn in their styles. tree.odin turns the blocks into
// nodes

import "core:strings"

import "../markdown"


@(private)
Md_Kind :: enum u8 {
	Paragraph,
	Heading,
	Item,  // a list item: `marker` and its text, `level` its indentation
	Quote, // its lines without their '>', Markdown again
	Code,  // fenced, `lang` its fence's
	Rule,
	Table, // its lines as written, in the editor's font
}

@(private)
Md_Block :: struct {
	kind:   Md_Kind,
	text:   string, // temp
	spans:  []Text_Span, // temp; its text's inline styles
	level:  int,    // a heading's (1-6), an item's indentation (0, 1, ...)
	marker: string, // an item's: "•" or "1."
	lang:   string, // a code block's
}


// The blocks of Markdown text (temp). Fenced code keeps its tabs; elsewhere
// they are spaces. `as_written` leaves inline Markdown as it is, and a fence's
// line when it says more than a language, so nothing written is out of sight
@(private)
markdown_parse :: proc(text: string, as_written := false) -> []Md_Block {
	out := make([dynamic]Md_Block, context.temp_allocator)
	para := make([dynamic]string, context.temp_allocator)
	rest := text

	for {
		line, more := strings.split_lines_iterator(&rest)
		if !more do break
		as_given := line
		line = spaced(line)
		trimmed := strings.trim_space(line)
		indent := indentation(line)

		switch {
		case strings.has_prefix(trimmed, "```") || strings.has_prefix(trimmed, "~~~"):
			flush_paragraph(&out, &para, as_written)
			fence := trimmed[:3]
			lang := strings.trim_space(strings.trim_left(trimmed, fence[:1]))
			code := make([dynamic]string, context.temp_allocator)
			if as_written && first_word(lang) != lang {
				append(&code, trimmed)
			}
			for {
				code_line, has_line := strings.split_lines_iterator(&rest)
				if !has_line do break
				if strings.has_prefix(strings.trim_space(code_line), fence) do break
				append(&code, code_line)
			}
			joined := strings.join(code[:], "\n", context.temp_allocator)
			append(&out, Md_Block{kind = .Code, text = joined, lang = first_word(lang)})

		case trimmed == "":
			flush_paragraph(&out, &para, as_written)

		case is_rule(trimmed):
			flush_paragraph(&out, &para, as_written)
			append(&out, Md_Block{kind = .Rule})

		case strings.has_prefix(trimmed, "#") && heading_level(trimmed) > 0:
			flush_paragraph(&out, &para, as_written)
			level := heading_level(trimmed)
			heading := strings.trim_space(strings.trim_right(trimmed[level:], "#"))
			text, spans := inline_text(heading, as_written)
			append(&out, Md_Block{kind = .Heading, text = text, spans = spans, level = level})

		case strings.has_prefix(trimmed, ">"):
			flush_paragraph(&out, &para, as_written)
			quoted := make([dynamic]string, context.temp_allocator)
			append(&quoted, quote_body(strings.trim_space(as_given)))
			for strings.has_prefix(strings.trim_space(peek_line(rest)), ">") {
				next, _ := strings.split_lines_iterator(&rest)
				append(&quoted, quote_body(strings.trim_space(next)))
			}
			joined := strings.join(quoted[:], "\n", context.temp_allocator)
			append(&out, Md_Block{kind = .Quote, text = joined})

		case strings.has_prefix(trimmed, "|"):
			flush_paragraph(&out, &para, as_written)
			rows := make([dynamic]string, context.temp_allocator)
			append(&rows, trimmed)
			for strings.has_prefix(strings.trim_space(peek_line(rest)), "|") {
				next, _ := strings.split_lines_iterator(&rest)
				append(&rows, strings.trim_space(next))
			}
			joined := strings.join(rows[:], "\n", context.temp_allocator)
			append(&out, Md_Block{kind = .Table, text = spaced(joined)})

		case:
			if marker, body, ok := list_item(trimmed); ok {
				flush_paragraph(&out, &para, as_written)

				// Its text, with the lines that carry it on
				item := make([dynamic]string, context.temp_allocator)
				append(&item, body)
				for continues_item(peek_line(rest)) {
					next, _ := strings.split_lines_iterator(&rest)
					append(&item, strings.trim_space(next))
				}
				joined := strings.join(item[:], " ", context.temp_allocator)
				text, spans := inline_text(spaced(joined), as_written)
				block := Md_Block {
					kind   = .Item,
					text   = text,
					spans  = spans,
					level  = indent / 2,
					marker = marker,
				}
				append(&out, block)
				continue
			}

			// A paragraph's line; two trailing spaces or a backslash end it
			hard_break := strings.has_suffix(line, "  ") || strings.has_suffix(trimmed, `\`)
			append(&para, strings.trim_right(trimmed, `\`))
			if hard_break do append(&para, "\n")
		}
	}
	flush_paragraph(&out, &para, as_written)
	return out[:]
}


// Text with its tabs as spaces (temp)
@(private = "file")
spaced :: proc(s: string) -> string {
	if strings.index_byte(s, '\t') < 0 do return s

	sb := strings.builder_make(context.temp_allocator)
	write_expanded(&sb, s, nil)
	return strings.to_string(sb)
}


// The lines gathered so far as one paragraph
@(private = "file")
flush_paragraph :: proc(
	out: ^[dynamic]Md_Block,
	para: ^[dynamic]string,
	as_written: bool,
) {
	if len(para) == 0 do return

	sb := strings.builder_make(context.temp_allocator)
	for part, i in para {
		if part == "\n" {
			strings.write_byte(&sb, '\n')
			continue
		}
		after_break := i > 0 && para[i - 1] == "\n"
		if i > 0 && !after_break {
			strings.write_byte(&sb, ' ')
		}
		strings.write_string(&sb, part)
	}
	text, spans := inline_text(strings.trim_space(strings.to_string(sb)), as_written)
	append(out, Md_Block{kind = .Paragraph, text = text, spans = spans})
	clear(para)
}


// The next line of `rest`, without taking it
@(private = "file")
peek_line :: proc(rest: string) -> string {
	end := strings.index_byte(rest, '\n')
	return end < 0 ? rest : rest[:end]
}


// Columns of leading spaces, a tab as four
@(private = "file")
indentation :: proc(line: string) -> int {
	n := 0
	for i in 0 ..< len(line) {
		switch line[i] {
		case ' ':  n += 1
		case '\t': n += 4
		case:      return n
		}
	}
	return n
}


// A list item's marker ("•" for a bullet, the number for an ordered one) and
// its text
@(private = "file")
list_item :: proc(s: string) -> (marker, body: string, ok: bool) {
	if len(s) >= 2 && (s[0] == '-' || s[0] == '*' || s[0] == '+') && is_blank(s[1]) {
		body = strings.trim_space(s[2:])

		// A task list's box
		if strings.has_prefix(body, "[ ] ") do return "☐", body[4:], true
		if strings.has_prefix(body, "[x] ") || strings.has_prefix(body, "[X] ") {
			return "☑", body[4:], true
		}
		return "•", body, true
	}

	digits := 0
	for digits < len(s) && digits < 9 && s[digits] >= '0' && s[digits] <= '9' {
		digits += 1
	}
	if digits == 0 || digits + 1 >= len(s) {
		return
	}
	closes := s[digits] == '.' || s[digits] == ')'
	if !closes || !is_blank(s[digits + 1]) {
		return
	}
	return s[:digits + 1], strings.trim_space(s[digits + 2:]), true
}


@(private = "file")
is_blank :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t'
}


// Whether a line carries a list item's text on: indented, not blank, not
// another item or block
@(private = "file")
continues_item :: proc(line: string) -> bool {
	trimmed := strings.trim_space(line)
	if trimmed == "" || indentation(line) < 2 {
		return false
	}

	_, _, item := list_item(trimmed)
	fence := strings.has_prefix(trimmed, "```") || strings.has_prefix(trimmed, "~~~")
	return !item && !fence && !strings.has_prefix(trimmed, ">")
}


// A quoted line without its '>' and the space after it
@(private = "file")
quote_body :: proc(s: string) -> string {
	body := s[1:]
	if strings.has_prefix(body, " ") do body = body[1:]
	return body
}


// An ATX heading's level, or 0: one to six '#' and a space (or nothing more)
@(private = "file")
heading_level :: proc(s: string) -> int {
	n := 0
	for n < len(s) && s[n] == '#' {
		n += 1
	}
	if n == 0 || n > 6 {
		return 0
	}
	if n < len(s) && s[n] != ' ' && s[n] != '\t' {
		return 0
	}
	return n
}


// "---", "***" or "___" (spaces between allowed)
@(private = "file")
is_rule :: proc(s: string) -> bool {
	c := s[0]
	if c != '-' && c != '*' && c != '_' {
		return false
	}

	n := 0
	for i in 0 ..< len(s) {
		switch s[i] {
		case c:   n += 1
		case ' ': continue
		case:     return false
		}
	}
	return n >= 3
}


@(private = "file")
first_word :: proc(s: string) -> string {
	end := strings.index_any(s, " \t{")
	return end < 0 ? s : s[:end]
}


@(private = "file")
inline_text :: proc(s: string, as_written: bool) -> (text: string, spans: []Text_Span) {
	if as_written do return s, nil
	return inline_styled(s)
}


// Text without its inline Markdown, and the spans of it in a style or a link
// (temp): markers dropped, escapes and entities resolved, a link's text kept
// with its destination, an image's alt text as a link to it. Raw HTML, math
// and wikilinks stay as written
@(private)
inline_styled :: proc(s: string) -> (text: string, spans: []Text_Span) {
	parsed := make([dynamic]markdown.Span, context.temp_allocator)
	markdown.inline_parse(s, nil, &parsed)
	if len(parsed) == 0 do return s, nil

	// Each byte's styles and link (an index into `urls`, from 1), the bytes
	// markers take, and the bytes an entity stands for
	marks := Inline_Marks {
		styles = make([]Span_Styles, len(s), context.temp_allocator),
		links  = make([]u16, len(s), context.temp_allocator),
		hidden = make([]bool, len(s), context.temp_allocator),
		swaps  = make(map[int]string, context.temp_allocator),
		urls   = make([dynamic]string, context.temp_allocator),
	}
	for sp in parsed {
		mark_span(&marks, s, sp)
	}

	return styled_text(&marks, s)
}


@(private = "file")
Inline_Marks :: struct {
	styles: []Span_Styles,
	links:  []u16,
	hidden: []bool,
	swaps:  map[int]string,
	urls:   [dynamic]string,
}


// Marks what a parsed span hides and styles
@(private = "file")
mark_span :: proc(m: ^Inline_Marks, s: string, sp: markdown.Span) {
	lo, hi := int(sp.lo), int(sp.hi)
	open_hi, close_lo := int(sp.open_hi), int(sp.close_lo)
	markers := true

	#partial switch sp.kind {
	case .Emph:
		add_style(m, open_hi, close_lo, .Italic)
	case .Strong:
		add_style(m, open_hi, close_lo, .Bold)
	case .Strike:
		add_style(m, open_hi, close_lo, .Strike)
	case .Highlight:
		// Its markers only

	case .Code:
		// A space each side of the code goes when both have one (``` `` `x` `` ```)
		inner := s[open_hi:close_lo]
		padded := len(inner) >= 2 && inner[0] == ' ' && inner[len(inner) - 1] == ' '
		if padded && strings.trim_space(inner) != "" {
			open_hi += 1
			close_lo -= 1
		}
		add_style(m, open_hi, close_lo, .Code)

	case .Link, .Image:
		url := s[sp.url[0]:sp.url[1]]
		if !sp.reference && !sp.embed {
			add_link(m, open_hi, close_lo, unescaped(url))
		}

	case .Autolink:
		url := s[open_hi:close_lo]
		if !has_scheme(url) do url = strings.concatenate({"mailto:", url}, context.temp_allocator)
		add_link(m, open_hi, close_lo, url)

	case .Url:
		url := s[lo:hi]
		switch {
		case strings.has_prefix(url, "www."):
			url = strings.concatenate({"https://", url}, context.temp_allocator)
		case !has_scheme(url):
			url = strings.concatenate({"mailto:", url}, context.temp_allocator)
		}
		add_link(m, lo, hi, url)
		markers = false

	case .Escape, .Hard_Break:
		// The backslash
		hide(m, lo, open_hi)
		markers = false

	case .Entity:
		hide(m, lo, hi)
		m.swaps[lo] = unescaped(s[lo:hi])
		markers = false

	case:
		// Raw HTML, math, wikilinks and footnotes as written
		markers = false
	}

	if markers {
		hide(m, lo, open_hi)
		hide(m, close_lo, hi)
	}
}


// Escapes and entities resolved (temp), cleaned as the tree's text is: an
// entity can stand for a control character the cleaned text had none of
@(private = "file")
unescaped :: proc(s: string) -> string {
	return clean_text(markdown.unescape(s), context.temp_allocator)
}


@(private = "file")
add_style :: proc(m: ^Inline_Marks, lo, hi: int, style: Span_Style) {
	for i in lo ..< hi {
		m.styles[i] += {style}
	}
}


@(private = "file")
add_link :: proc(m: ^Inline_Marks, lo, hi: int, url: string) {
	if len(m.urls) >= int(max(u16)) do return

	append(&m.urls, url)
	for i in lo ..< hi {
		m.links[i] = u16(len(m.urls))
	}
}


@(private = "file")
hide :: proc(m: ^Inline_Marks, lo, hi: int) {
	for i in lo ..< hi {
		m.hidden[i] = true
	}
}


// The text without what is hidden, and its runs of the same styles and link
// as spans (those with neither left out)
@(private = "file")
styled_text :: proc(m: ^Inline_Marks, s: string) -> (string, []Text_Span) {
	sb := strings.builder_make(context.temp_allocator)
	spans := make([dynamic]Text_Span, context.temp_allocator)
	open: Text_Span
	link: u16

	for i in 0 ..< len(s) {
		swap, swapped := m.swaps[i]
		if m.hidden[i] && !swapped {
			continue
		}

		// A span ends where the styles or the link change
		at := u32(len(sb.buf))
		if m.styles[i] != open.style || m.links[i] != link {
			close_span(&spans, open, at)
			open = {start = at, style = m.styles[i]}
			link = m.links[i]
			if link > 0 do open.url = m.urls[link - 1]
		}

		if swapped {
			strings.write_string(&sb, swap)
		} else {
			strings.write_byte(&sb, s[i])
		}
	}
	close_span(&spans, open, u32(len(sb.buf)))
	return strings.to_string(sb), spans[:]
}


// Adds a span ending at `end`, if it has text and a style or link
@(private = "file")
close_span :: proc(spans: ^[dynamic]Text_Span, span: Text_Span, end: u32) {
	if end <= span.start do return
	if span.style == {} && span.url == "" {
		return
	}

	out := span
	out.end = end
	append(spans, out)
}


// Whether a destination starts with a URL scheme ("https:", "mailto:"); one
// letter before ':' is a Windows drive
@(private)
has_scheme :: proc(s: string) -> bool {
	colon := strings.index_byte(s, ':')
	if colon < 2 do return false

	for c in transmute([]u8)s[:colon] {
		is_letter := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		is_digit := c >= '0' && c <= '9'
		if !is_letter && !is_digit && c != '+' && c != '.' && c != '-' {
			return false
		}
	}
	return true
}
