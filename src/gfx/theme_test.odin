package gfx

import "core:fmt"
import "core:math"
import "core:testing"

import clay "../../vendor/clay-odin"

// The contrast floors are theme.odin's (Floor, syntax_floor)

// Body text stays near black or white: its OKLCH chroma at most this
TEXT_MAX_CHROMA :: 0.08

// What a theme draws its text over
@(private = "file")
Surfaces :: struct {
	base:  [dynamic]Named,
	lists: [dynamic]Named, // hovered and selected rows
	code:  [dynamic]Named, // what goes behind code
	text:  [dynamic]Named, // highlights behind body text in the editor
}

@(private = "file")
Named :: struct {
	name:  string,
	color: clay.Color,
}


// Every theme's text reads on everything it is drawn over
@(test)
test_theme_contrast :: proc(t: ^testing.T) {
	for spec in THEMES {
		th := theme_from_spec(spec)
		s := surfaces(th)
		defer delete(s.base)
		defer delete(s.lists)
		defer delete(s.code)
		defer delete(s.text)

		// Interface text
		row := s.lists[:]
		expect_text(t, spec.key, "text", th.text, s.base[:], BODY_FLOOR, row)
		expect_text(t, spec.key, "text", th.text, nil, BODY_FLOOR, s.text[:])
		expect_text(t, spec.key, "text_bright", th.text_bright, s.base[:], BODY_FLOOR, row)
		expect_text(t, spec.key, "text_dim", th.text_dim, s.base[:], SECONDARY_FLOOR, row)
		expect_text(t, spec.key, "text_faint", th.text_faint, s.base[:], FAINT_FLOOR, row)
		expect_text(t, spec.key, "text_faint", th.text_faint, nil, FAINT_FLOOR, s.code[:1])
		expect_text(t, spec.key, "accent_text", th.accent_text, s.base[:], SECONDARY_FLOOR, row)
		expect_text(t, spec.key, "error", th.error, s.base[:], SECONDARY_FLOOR, row[:1])

		// Links (and icons on rows) in the accent's text color, over what is behind
		// body text
		expect_text(t, spec.key, "accent_text", th.accent_text, nil, SECONDARY_FLOOR, s.text[:])

		// File and folder icons in lists (the sidebar, the finder, the search's
		// panel): dim, or the accent's text on the selected row, 3:1 on all they
		// are drawn over, as WCAG asks of icons
		for b in ([]Named{s.base[0], s.base[1], s.lists[0], s.lists[1]}) {
			expect_ratio(t, spec.key, "file icon", th.text_dim, b.name, b.color, 3)
		}
		expect_ratio(t, spec.key, "selected file icon", th.accent_text, "selected", th.selected, 3)

		// Button labels, at rest and under the pointer; focus edges and icons
		k := spec.key
		expect_ratio(t, k, "on_accent", th.on_accent, "accent", th.accent, 4.5)
		expect_ratio(t, k, "on_accent", th.on_accent, "accent_hover", th.accent_hover, 4.5)
		expect_ratio(t, k, "on_error", th.on_error, "error", th.error, 4.5)
		expect_ratio(t, k, "on_error", th.on_error, "error_hover", th.error_hover, 4.5)
		for b in s.base {
			expect_ratio(t, k, "accent", th.accent, b.name, b.color, 3)
		}
		expect_ratio(t, k, "caret", th.caret, "bg", th.bg, 3)
		expect_ratio(t, k, "caret", th.caret, "current_line", th.current_line, 3)

		// Code: on the editor's background, and on what can be behind it
		for c, h in th.syntax {
			name := fmt.tprint(h)
			expect_text(t, k, name, c, s.base[:1], syntax_floor(h), s.code[:])
		}

		// Completion and symbol kinds: syntax colors as short labels on a popup's
		// panel and its rows, held to the floor for labels on highlights
		for c, h in th.syntax {
			if h == .None || h == .Comment || h == .Punctuation {
				continue
			}

			name := fmt.tprintf("%v kind", h)
			expect_ratio(t, k, name, c, "panel", th.panel, SECONDARY_FLOOR.highlight)
			expect_text(t, k, name, c, nil, SECONDARY_FLOOR, row)
		}

		// A file's change letter (bold) on its row in the Git pane
		git_colors := [?]Named {
			{"git_added", th.git_added},
			{"git_modified", th.git_modified},
			{"git_deleted", th.git_deleted},
			{"git_renamed", th.git_renamed},
			{"git_conflict", th.git_conflict},
		}
		for c in git_colors {
			expect_text(t, k, c.name, c.color, s.base[:], FAINT_FLOOR, nil)
			expect_text(t, k, c.name, c.color, nil, SECONDARY_FLOOR, row)
		}
		expect_terminal(t, spec, th)
	}
}


// Body text is near black or white, and the brightest text is at least as strong
@(test)
test_theme_text_is_neutral :: proc(t: ^testing.T) {
	for spec in THEMES {
		th := theme_from_spec(spec)
		body := [?]Named{
			{"text", th.text},
			{"text_bright", th.text_bright},
			{"syntax None", th.syntax[.None]},
		}
		for b in body {
			c := oklch_chroma(b.color)
			testing.expectf(
				t,
				c <= TEXT_MAX_CHROMA,
				"%s: %s has chroma %.3f, more than %.2f",
				spec.key,
				b.name,
				c,
				TEXT_MAX_CHROMA,
			)
		}

		bright := contrast_ratio(th.text_bright, th.bg)
		text := contrast_ratio(th.text, th.bg)
		testing.expectf(
			t,
			bright >= text,
			"%s: text_bright (%.2f:1) is weaker than text (%.2f:1)",
			spec.key,
			bright,
			text,
		)
	}
}


// Surfaces and lines show against what is around them
@(test)
test_theme_surfaces :: proc(t: ^testing.T) {
	for spec in THEMES {
		th := theme_from_spec(spec)
		find := over(th.bg, th.find_match)
		k := spec.key
		expect_ratio(t, k, "border", th.border, "bg", th.bg, 1.2)
		expect_ratio(t, k, "border", th.border, "panel", th.panel, 1.05)
		expect_ratio(t, k, "selection", th.selection, "bg", th.bg, 1.25)
		expect_ratio(t, k, "selected", th.selected, "panel", th.panel, 1.2)
		expect_ratio(t, k, "hover", th.hover, "panel", th.panel, 1.06)
		expect_ratio(t, k, "find_match", find, "bg", th.bg, 1.2)
		expect_ratio(t, k, "md_rule", th.md_rule, "bg", th.bg, 1.3)
		expect_ratio(t, k, "bracket_match", th.bracket_match, "current_line", th.current_line, 1.1)
		expect_ratio(t, k, "bracket_match", th.bracket_match, "bg", th.bg, 1.1)
	}
}


@(test)
test_contrast_ratio :: proc(t: ^testing.T) {
	black, white := rgb(0x000000), rgb(0xffffff)
	testing.expect(t, abs(contrast_ratio(black, white) - 21) < 0.01)
	testing.expect(t, abs(contrast_ratio(white, white) - 1) < 0.001)
	testing.expect(t, abs(contrast_ratio(rgb(0x767676), white) - 4.54) < 0.01)
}


// The surfaces text is drawn over, highlights composited over the background
@(private = "file")
surfaces :: proc(th: Theme) -> (s: Surfaces) {
	append(&s.base, Named{"bg", th.bg}, Named{"panel", th.panel})
	append(&s.lists, Named{"hover", th.hover}, Named{"selected", th.selected})

	// The first three are behind other text too, the first one behind line numbers
	append(
		&s.code,
		Named{"current_line", th.current_line},
		Named{"md_code_bg", th.md_code_bg},
		Named{"selection", th.selection},
		Named{"diff_added", th.diff_added},
		Named{"diff_removed", th.diff_removed},
		Named{"diff_added_word", th.diff_added_word},
		Named{"diff_removed_word", th.diff_removed_word},
		Named{"find_match", over(th.bg, th.find_match)},
		Named{"find_match on current_line", over(th.current_line, th.find_match)},
		Named{"bracket_match", th.bracket_match},
		Named{"word_match", th.word_match},
	)
	append(&s.text, ..s.code[:3])
	append(&s.text, Named{"md_mark_bg", over(th.bg, th.md_mark_bg)})
	return
}


// The terminal's default colors and the colors programs print text in
@(private = "file")
expect_terminal :: proc(t: ^testing.T, spec: Theme_Spec, th: Theme) {
	// Black (dark themes) or white (light ones) is for backgrounds
	text_colors := [?]int{1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14}
	for i in text_colors {
		name := fmt.tprintf("ansi %d", i)
		expect_ratio(t, spec.key, name, th.ansi[i], "bg", th.bg, 3)
	}

	// The white beside the default text color in a dark theme, the black in a light one
	fg_side := spec.dark ? []int{7, 15} : []int{0}
	for i in fg_side {
		name := fmt.tprintf("ansi %d", i)
		expect_ratio(t, spec.key, name, th.ansi[i], "bg", th.bg, 4.5)
	}

	// Git and status colors on the panels
	for i in 1 ..= 5 {
		name := fmt.tprintf("ansi %d", i)
		expect_ratio(t, spec.key, name, th.ansi[i], "panel", th.panel, 3)
	}
}


@(private = "file")
expect_text :: proc(
	t: ^testing.T,
	key, name: string,
	fg: clay.Color,
	base: []Named,
	floor: Floor,
	highlights: []Named,
) {
	for b in base {
		expect_ratio(t, key, name, fg, b.name, b.color, floor.base)
	}
	for h in highlights {
		expect_ratio(t, key, name, fg, h.name, h.color, floor.highlight)
	}
}


@(private = "file")
expect_ratio :: proc(
	t: ^testing.T,
	key, name: string,
	fg: clay.Color,
	bg_name: string,
	bg: clay.Color,
	floor: f32,
) {
	r := contrast_ratio(fg, bg)
	testing.expectf(
		t,
		r >= floor,
		"%s: %s on %s is %.2f:1, needs %.2f",
		key,
		name,
		bg_name,
		r,
		floor,
	)
}


// A translucent color over an opaque one
@(private = "file")
over :: proc(base, top: clay.Color) -> clay.Color {
	return mix(base, top, top.a / 255)
}


// OKLCH chroma of an opaque sRGB color
@(private = "file")
oklch_chroma :: proc(c: clay.Color) -> f32 {
	lab := to_oklab(c)
	return math.sqrt(lab.y * lab.y + lab.z * lab.z)
}
