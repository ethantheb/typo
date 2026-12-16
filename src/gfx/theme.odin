package gfx

import "core:math"

import clay "../../vendor/clay-odin"

import "../syntax"

// Colors used by the UI, the text view and the terminal. Clay colors are
// 0..255 floats. The active set is `theme`, chosen by name in the settings


Theme :: struct {
	bg:           clay.Color, // editor background
	panel:        clay.Color, // sidebar, popups
	statusbar:    clay.Color,
	border:       clay.Color,
	hover:        clay.Color,
	selected:     clay.Color, // selected list row
	text:         clay.Color,
	text_dim:     clay.Color,
	text_faint:   clay.Color, // line numbers
	text_bright:  clay.Color,
	gutter:       clay.Color,
	accent:       clay.Color, // fills, focus edges, icons on the panes' own surfaces
	accent_text:  clay.Color, // the accent as text and on rows: links, matches, row icons
	on_accent:    clay.Color, // a label on an accent fill
	accent_hover: clay.Color, // an accent fill under the pointer
	error:        clay.Color,
	on_error:     clay.Color, // a label on an error fill
	error_hover:  clay.Color,
	selection:    clay.Color, // text selection
	current_line: clay.Color,
	caret:        clay.Color,
	backdrop:     clay.Color, // dims the window behind modal popups
	find_match:   clay.Color, // search matches, behind the text (derived from yellow)
	// The text view, derived from the colors above
	word_match:    clay.Color, // the word at the caret where else it is, behind the text
	bracket_match: clay.Color, // behind the bracket beside the caret and its match
	ruler:         clay.Color, // the rulers setting's column lines
	// Rendered Markdown, derived from the colors above
	md_code_bg:   clay.Color, // code blocks and code spans
	md_mark_bg:   clay.Color, // ==highlighted== text
	md_heading:   clay.Color,
	md_link:      clay.Color,
	md_marker:    clay.Color, // syntax shown where the caret is
	md_rule:      clay.Color, // quote bars, thematic breaks, table lines
	// Git, derived from the terminal colors: a file's change, and diffs
	git_added:    clay.Color, // added and untracked files
	git_modified: clay.Color,
	git_deleted:  clay.Color,
	git_renamed:  clay.Color,
	git_conflict: clay.Color,
	diff_added:   clay.Color, // behind a line the new side adds
	diff_removed: clay.Color, // behind a line the old side loses
	diff_added_word:   clay.Color, // behind what changed within a changed line
	diff_removed_word: clay.Color,
	diff_filler:  clay.Color, // rows where a side has no line
	syntax:       [syntax.Highlight]clay.Color,
	// Terminal colors 0-15: black red green yellow blue magenta cyan white, then bright
	ansi:         [16]clay.Color,
}

// A built-in theme, with colors as 0xRRGGBB. The status bar uses `panel`, the
// gutter `bg`, and the backdrop depends on `dark`. theme_test.odin holds every
// theme to the contrast floors its text needs
Theme_Spec :: struct {
	key:          string, // in settings.toml
	name:         string, // in the theme list
	family:       string, // themes that are dark and light versions of one design
	dark:         bool,
	bg, panel, border, hover, selected: u32,
	text, text_dim, text_faint, text_bright: u32,
	accent, error, selection, current_line, caret: u32,
	accent_text:  u32, // when the accent fill is too dark or light for text; 0 is `accent`
	syntax:       [syntax.Highlight]u32,
	ansi:         [16]u32,
}

DEFAULT_THEME :: "typo-dark"

// Each theme's colors are its upstream's, but where one would be below its
// contrast floor (theme_test.odin): there it is moved in OKLab lightness,
// keeping its hue and, where the sRGB gamut allows, its chroma, so light
// themes' syntax colors are deeper than upstream's. Body text's chroma is at
// most TEXT_MAX_CHROMA, so Tokyo Night Day's text is navy rather than blue
THEMES := [?]Theme_Spec {
	// Near-black neutral greys for surfaces and text, with muted, almost pastel
	// reds and blues for syntax
	{
		key = "typo-dark", name = "Typo Dark", family = "Typo", dark = true,
		bg = 0x0a0a0a, panel = 0x111111, border = 0x262626, hover = 0x1c1c1c, selected = 0x262626,
		text = 0xd4d4d4, text_dim = 0x868686, text_faint = 0x616161, text_bright = 0xededed,
		accent = 0x79a8e8, error = 0xe88a88, selection = 0x2e2e2e,
		current_line = 0x131313, caret = 0xd4d4d4,
		syntax = {
			.None             = 0xd4d4d4, .Comment   = 0x7a7a7a, .Keyword     = 0xe88a88,
			.String           = 0xa4c6ec, .Escape    = 0x79a8e8, .Number      = 0x7fb1e6,
			.Constant         = 0x7fb1e6, .Type      = 0xe4a6a0, .Function    = 0xc4b0ec,
			.Variable_Builtin = 0xe88a88, .Parameter = 0xdcdcdc, .Property    = 0x92bae6,
			.Namespace        = 0xe4a6a0, .Operator  = 0xd69694, .Punctuation = 0x8c8c8c,
			.Attribute        = 0x92bae6, .Label     = 0xd4d4d4,
		},
		ansi = {
			0x4a4a4a, 0xe88a88, 0x7ec48e, 0xdebe78, 0x7fb1e6, 0xc4b0ec, 0x78c8d0, 0xb4b4b4,
			0x707070, 0xf4a8a2, 0x96d8a2, 0xecce8c, 0xa4c6ec, 0xd6c4f4, 0x94d8de, 0xededed,
		},
	},
	// GitHub Light with the same roles; syntax colors deeper but still muted
	{
		key = "typo-light", name = "Typo Light", family = "Typo",
		bg = 0xffffff, panel = 0xf6f8fa, border = 0xd8dee4, hover = 0xeaeef2, selected = 0xd7e4f4,
		text = 0x24292f, text_dim = 0x656d76, text_faint = 0x888f98, text_bright = 0x0f1419,
		accent = 0x0969da, error = 0xc44048, selection = 0xc4defa,
		current_line = 0xf6f8fa, caret = 0x24292f,
		syntax = {
			.None             = 0x24292f, .Comment   = 0x6e7781, .Keyword     = 0xc44048,
			.String           = 0x1c488c, .Escape    = 0x2864be, .Number      = 0x1e5aaa,
			.Constant         = 0x1e5aaa, .Type      = 0xa84e4a, .Function    = 0x7450be,
			.Variable_Builtin = 0xc44048, .Parameter = 0x3c424a, .Property    = 0x2864aa,
			.Namespace        = 0xa84e4a, .Operator  = 0xb05054, .Punctuation = 0x6e7781,
			.Attribute        = 0x2864aa, .Label     = 0x24292f,
		},
		ansi = {
			0x24292f, 0xc44048, 0x1a7f37, 0x9a6700, 0x1c488c, 0x7450be, 0x1b7c83, 0x6e7781,
			0x57606a, 0xa40e26, 0x116329, 0x7d4e00, 0x0969da, 0x8250df, 0x3192aa, 0x8c959f,
		},
	},
	// Atom's One Dark (atom/atom packages/one-dark-syntax, colors.less), the
	// palette One Dark Pro and Zed's One started from
	{
		key = "one-dark", name = "One Dark", family = "One", dark = true,
		bg = 0x282c34, panel = 0x21252b, border = 0x181a1f, hover = 0x2c313a, selected = 0x323844,
		text = 0xb5bcc9, text_dim = 0x8f949e, text_faint = 0x6e7689, text_bright = 0xd7dae0,
		accent = 0x5a90fd, error = 0xe47079, selection = 0x3e4451,
		current_line = 0x2c313c, caret = 0x528bff, accent_text = 0x6094fb,
		syntax = {
			.None             = 0xb3bac7, .Comment   = 0x757c8a, .Keyword     = 0xc678dd,
			.String           = 0x98c379, .Escape    = 0x56b6c2, .Number      = 0xd19a66,
			.Constant         = 0xd19a66, .Type      = 0xe5c07b, .Function    = 0x61afef,
			.Variable_Builtin = 0xe47079, .Parameter = 0xabb2bf, .Property    = 0xe47079,
			.Namespace        = 0xe5c07b, .Operator  = 0x56b6c2, .Punctuation = 0xabb2bf,
			.Attribute        = 0xd19a66, .Label     = 0xabb2bf,
		},
		ansi = {
			0x3f4451, 0xe06c75, 0x98c379, 0xe5c07b, 0x61afef, 0xc678dd, 0x56b6c2, 0xabb2bf,
			0x6f7784, 0xf07c85, 0xa8d389, 0xf0cb8b, 0x71bfff, 0xd688ed, 0x66c6d2, 0xdcdfe4,
		},
	},
	// Atom's One Light (atom/atom packages/one-light-syntax, colors.less)
	{
		key = "one-light", name = "One Light", family = "One",
		bg = 0xfafafa, panel = 0xeaeaeb, border = 0xdbdbdc, hover = 0xe2e2e3, selected = 0xd5d5d7,
		text = 0x383a42, text_dim = 0x666973, text_faint = 0x858587, text_bright = 0x232324,
		accent = 0x4a64f4, error = 0xc2352c, selection = 0xe0e0e2,
		current_line = 0xf0f0f1, caret = 0x526fff, accent_text = 0x4159e7,
		syntax = {
			.None             = 0x383a42, .Comment   = 0x8e8f95, .Keyword     = 0xa626a4,
			.String           = 0x318332, .Escape    = 0x037aae, .Number      = 0x986801,
			.Constant         = 0x986801, .Type      = 0x9a6908, .Function    = 0x356be4,
			.Variable_Builtin = 0xcd4036, .Parameter = 0x383a42, .Property    = 0xcd4036,
			.Namespace        = 0x9a6908, .Operator  = 0x037aae, .Punctuation = 0x383a42,
			.Attribute        = 0x986801, .Label     = 0x383a42,
		},
		ansi = {
			0x383a42, 0xe45649, 0x459644, 0xb37a03, 0x4078f2, 0xa626a4, 0x0184bc, 0xa0a1a7,
			0x4f525e, 0xca1243, 0x3d8c3c, 0x986801, 0x2e62d9, 0x8b2b89, 0x0997b3, 0x696c77,
		},
	},
	// GitHub Dark Default and Light Default (primer/github-vscode-theme,
	// themes/dark-default.json and light-default.json)
	{
		key = "github-dark", name = "GitHub Dark", family = "GitHub", dark = true,
		bg = 0x0d1117, panel = 0x010409, border = 0x30363d, hover = 0x161b22, selected = 0x21262d,
		text = 0xe6edf3, text_dim = 0x8d96a0, text_faint = 0x6e7681, text_bright = 0xffffff,
		accent = 0x2f81f7, error = 0xf85149, selection = 0x264f78,
		current_line = 0x161b22, caret = 0x2f81f7, accent_text = 0x58a6ff,
		syntax = {
			.None             = 0xe6edf3, .Comment   = 0x8b949e, .Keyword     = 0xff7b72,
			.String           = 0xa5d6ff, .Escape    = 0xff7b72, .Number      = 0x79c0ff,
			.Constant         = 0x79c0ff, .Type      = 0xffa657, .Function    = 0xd2a8ff,
			.Variable_Builtin = 0x79c0ff, .Parameter = 0xe6edf3, .Property    = 0x79c0ff,
			.Namespace        = 0xffa657, .Operator  = 0xff7b72, .Punctuation = 0xe6edf3,
			.Attribute        = 0x79c0ff, .Label     = 0xe6edf3,
		},
		ansi = {
			0x484f58, 0xff7b72, 0x3fb950, 0xd29922, 0x58a6ff, 0xbc8cff, 0x39c5cf, 0xb1bac4,
			0x6e7681, 0xffa198, 0x56d364, 0xe3b341, 0x79c0ff, 0xd2a8ff, 0x56d4dd, 0xffffff,
		},
	},
	{
		key = "github-light", name = "GitHub Light", family = "GitHub",
		bg = 0xffffff, panel = 0xf6f8fa, border = 0xd0d7de, hover = 0xeaeef2, selected = 0xcfe6f1,
		text = 0x1f2328, text_dim = 0x656d76, text_faint = 0x87909a, text_bright = 0x0d1117,
		accent = 0x0969da, error = 0xcf222e, selection = 0xb6e3ff,
		current_line = 0xf6f8fa, caret = 0x0969da, accent_text = 0x015ec8,
		syntax = {
			.None             = 0x1f2328, .Comment   = 0x6e7781, .Keyword     = 0xcf222e,
			.String           = 0x0a3069, .Escape    = 0xcf222e, .Number      = 0x0550ae,
			.Constant         = 0x0550ae, .Type      = 0x953800, .Function    = 0x804ddc,
			.Variable_Builtin = 0x0550ae, .Parameter = 0x1f2328, .Property    = 0x0550ae,
			.Namespace        = 0x953800, .Operator  = 0xcf222e, .Punctuation = 0x1f2328,
			.Attribute        = 0x0550ae, .Label     = 0x1f2328,
		},
		ansi = {
			0x24292f, 0xcf222e, 0x116329, 0x4d2d00, 0x0969da, 0x8250df, 0x1b7c83, 0x6e7781,
			0x57606a, 0xa40e26, 0x1a7f37, 0x633c01, 0x218bff, 0xa475f9, 0x3192aa, 0x8c959f,
		},
	},
	// VS Code's Dark Modern and Light Modern, with Dark+ / Light+ syntax colors
	// (microsoft/vscode extensions/theme-defaults/themes)
	{
		key = "vscode-dark", name = "VS Code Dark", family = "VS Code", dark = true,
		bg = 0x1f1f1f, panel = 0x181818, border = 0x2e2e2e, hover = 0x2a2d2e, selected = 0x04395e,
		text = 0xcccccc, text_dim = 0x9d9d9d, text_faint = 0x6e7681, text_bright = 0xffffff,
		accent = 0x0078d4, error = 0xf85149, selection = 0x264f78,
		current_line = 0x282828, caret = 0xaeafad, accent_text = 0x4daafc,
		syntax = {
			.None             = 0xd4d4d4, .Comment   = 0x6a9955, .Keyword     = 0x5ba1db,
			.String           = 0xce9178, .Escape    = 0xd7ba7d, .Number      = 0xb5cea8,
			.Constant         = 0x4fc1ff, .Type      = 0x4ec9b0, .Function    = 0xdcdcaa,
			.Variable_Builtin = 0x5ba1db, .Parameter = 0x9cdcfe, .Property    = 0x9cdcfe,
			.Namespace        = 0x4ec9b0, .Operator  = 0xd4d4d4, .Punctuation = 0xd4d4d4,
			.Attribute        = 0xdcdcaa, .Label     = 0xc8c8c8,
		},
		ansi = {
			0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, 0xe5e5e5,
			0x6b6b6b, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6, 0x29b8db, 0xffffff,
		},
	},
	{
		key = "vscode-light", name = "VS Code Light", family = "VS Code",
		bg = 0xffffff, panel = 0xf8f8f8, border = 0xe5e5e5, hover = 0xf0f0f0, selected = 0xe0e2ed,
		text = 0x3b3b3b, text_dim = 0x6f6f6f, text_faint = 0x6e7681, text_bright = 0x000000,
		accent = 0x005fb8, error = 0xdf1a07, selection = 0xadd6ff,
		current_line = 0xf3f3f3, caret = 0x000000,
		syntax = {
			.None             = 0x3b3b3b, .Comment   = 0x008000, .Keyword     = 0x0000ff,
			.String           = 0xa31515, .Escape    = 0xe80d07, .Number      = 0x098658,
			.Constant         = 0x0070c1, .Type      = 0x247e98, .Function    = 0x795e26,
			.Variable_Builtin = 0x0000ff, .Parameter = 0x001080, .Property    = 0x001080,
			.Namespace        = 0x247e98, .Operator  = 0x000000, .Punctuation = 0x000000,
			.Attribute        = 0x795e26, .Label     = 0x000000,
		},
		ansi = {
			0x000000, 0xcd3131, 0x00a600, 0x91950c, 0x0451a5, 0xbc05bc, 0x0598bc, 0x555555,
			0x666666, 0xcd3131, 0x01ab04, 0x959a08, 0x0451a5, 0xbc05bc, 0x0598bc, 0xa5a5a5,
		},
	},
	// Solarized (ethanschoonover.com/solarized); roles after the original vim
	// colorscheme (types yellow, constants orange) and VS Code's (numbers magenta)
	{
		key = "solarized-dark", name = "Solarized Dark", family = "Solarized", dark = true,
		bg = 0x002b36, panel = 0x00212b, border = 0x0d3c48, hover = 0x073642, selected = 0x004454,
		text = 0xa4b5b8, text_dim = 0x7a9199, text_faint = 0x5c7780, text_bright = 0xc0cccc,
		accent = 0x3194db, error = 0xfb5249, selection = 0x274642,
		current_line = 0x073642, caret = 0x93a1a1,
		syntax = {
			.None             = 0xa4b5b8, .Comment   = 0x637a81, .Keyword     = 0x859900,
			.String           = 0x2aa198, .Escape    = 0xfb5249, .Number      = 0xf0539a,
			.Constant         = 0xe96637, .Type      = 0xb58900, .Function    = 0x3194db,
			.Variable_Builtin = 0xe96637, .Parameter = 0x839496, .Property    = 0x8187dc,
			.Namespace        = 0xb58900, .Operator  = 0x859900, .Punctuation = 0x657b83,
			.Attribute        = 0xe96637, .Label     = 0x8187dc,
		},
		ansi = {
			0x073642, 0xdc322f, 0x859900, 0xb58900, 0x268bd2, 0xd33682, 0x2aa198, 0xeee8d5,
			0x5e747b, 0xcb4b16, 0x5e747b, 0x657b83, 0x839496, 0x6c71c4, 0x93a1a1, 0xfdf6e3,
		},
	},
	{
		key = "solarized-light", name = "Solarized Light", family = "Solarized",
		bg = 0xfdf6e3, panel = 0xeee8d5, border = 0xddd6c1, hover = 0xe6dfcb, selected = 0xdad3be,
		text = 0x3a4f56, text_dim = 0x5a6b6d, text_faint = 0x7e8682, text_bright = 0x073642,
		accent = 0x0375b8, error = 0xcc1d20, selection = 0xe3dcc5,
		current_line = 0xf3ecd8, caret = 0x657b83, accent_text = 0x066dab,
		syntax = {
			.None             = 0x41565e, .Comment   = 0x839191, .Keyword     = 0x687803,
			.String           = 0x027e77, .Escape    = 0xd62b2a, .Number      = 0xcc2e7c,
			.Constant         = 0xc5460d, .Type      = 0x8e6b01, .Function    = 0x0475b8,
			.Variable_Builtin = 0xc5460d, .Parameter = 0x5e747c, .Property    = 0x6469bb,
			.Namespace        = 0x8e6b01, .Operator  = 0x687803, .Punctuation = 0x7f9092,
			.Attribute        = 0xc5460d, .Label     = 0x6469bb,
		},
		ansi = {
			0x073642, 0xdc322f, 0x7b8d02, 0xa67e00, 0x248ad1, 0xd33682, 0x249d94, 0x93a1a1,
			0x002b36, 0xcb4b16, 0x586e75, 0x657b83, 0x7f9092, 0x6c71c4, 0x839191, 0x839496,
		},
	},
	// Gruvbox, medium contrast (morhetz/gruvbox colors/gruvbox.vim): its palette and
	// highlight links (functions green, operators the text color)
	{
		key = "gruvbox-dark", name = "Gruvbox Dark", family = "Gruvbox", dark = true,
		bg = 0x282828, panel = 0x1d2021, border = 0x3c3836, hover = 0x32302f, selected = 0x504945,
		text = 0xebdbb2, text_dim = 0xa89984, text_faint = 0x8c7e73, text_bright = 0xfbf1c7,
		accent = 0xfabd2f, error = 0xfe533e, selection = 0x504945,
		current_line = 0x32302f, caret = 0xebdbb2,
		syntax = {
			.None             = 0xebdbb2, .Comment   = 0x928374, .Keyword     = 0xfd6752,
			.String           = 0xb8bb26, .Escape    = 0xfe8019, .Number      = 0xd3869b,
			.Constant         = 0xd3869b, .Type      = 0xfabd2f, .Function    = 0xb8bb26,
			.Variable_Builtin = 0xfe8019, .Parameter = 0x83a598, .Property    = 0x83a598,
			.Namespace        = 0x8ec07c, .Operator  = 0xebdbb2, .Punctuation = 0xa89984,
			.Attribute        = 0x8ec07c, .Label     = 0x83a598,
		},
		ansi = {
			0x3c3836, 0xd83228, 0x98971a, 0xd79921, 0x458588, 0xb16286, 0x689d6a, 0xa89984,
			0x928374, 0xfb4934, 0xb8bb26, 0xfabd2f, 0x83a598, 0xd3869b, 0x8ec07c, 0xebdbb2,
		},
	},
	{
		key = "gruvbox-light", name = "Gruvbox Light", family = "Gruvbox",
		bg = 0xfbf1c7, panel = 0xf2e5bc, border = 0xd5c4a1, hover = 0xebdbb2, selected = 0xd5c4a1,
		text = 0x3c3836, text_dim = 0x706459, text_faint = 0x8e806b, text_bright = 0x282828,
		accent = 0x996102, error = 0x9d0006, selection = 0xe6d6ad,
		current_line = 0xf2e5bc, caret = 0x3c3836, accent_text = 0x8f5b06,
		syntax = {
			.None             = 0x3c3836, .Comment   = 0x928374, .Keyword     = 0x9d0006,
			.String           = 0x746f03, .Escape    = 0xaf3a03, .Number      = 0x8f3f71,
			.Constant         = 0x8f3f71, .Type      = 0x996101, .Function    = 0x746f03,
			.Variable_Builtin = 0xaf3a03, .Parameter = 0x076678, .Property    = 0x076678,
			.Namespace        = 0x3e7755, .Operator  = 0x3c3836, .Punctuation = 0x7c6f64,
			.Attribute        = 0x3e7755, .Label     = 0x076678,
		},
		ansi = {
			0x3c3836, 0xcc241d, 0x888700, 0xad7906, 0x458588, 0xb16286, 0x619663, 0x7c6f64,
			0x928374, 0x9d0006, 0x79740e, 0xb57614, 0x076678, 0x8f3f71, 0x427b58, 0xa89984,
		},
	},
	// Catppuccin Mocha and Latte (catppuccin/palette, roles from its style guide)
	{
		key = "catppuccin-mocha", name = "Catppuccin Mocha", family = "Catppuccin", dark = true,
		bg = 0x1e1e2e, panel = 0x181825, border = 0x313244, hover = 0x262637, selected = 0x393b54,
		text = 0xcdd6f4, text_dim = 0x9399b2, text_faint = 0x6c7086, text_bright = 0xe6eafa,
		accent = 0xcba6f7, error = 0xf38ba8, selection = 0x414359,
		current_line = 0x262637, caret = 0xf5e0dc,
		syntax = {
			.None             = 0xcdd6f4, .Comment   = 0x9399b2, .Keyword     = 0xcba6f7,
			.String           = 0xa6e3a1, .Escape    = 0xf5c2e7, .Number      = 0xfab387,
			.Constant         = 0xfab387, .Type      = 0xf9e2af, .Function    = 0x89b4fa,
			.Variable_Builtin = 0xf38ba8, .Parameter = 0xeba0ac, .Property    = 0xb4befe,
			.Namespace        = 0xf9e2af, .Operator  = 0x89dceb, .Punctuation = 0x9399b2,
			.Attribute        = 0x94e2d5, .Label     = 0x74c7ec,
		},
		ansi = {
			0x45475a, 0xf38ba8, 0xa6e3a1, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xbac2de,
			0x676a7f, 0xf37799, 0x89d88b, 0xebd391, 0x74a8fc, 0xf2aede, 0x6bd7ca, 0xa6adc8,
		},
	},
	{
		key = "catppuccin-latte", name = "Catppuccin Latte", family = "Catppuccin",
		bg = 0xeff1f5, panel = 0xe6e9ef, border = 0xccd0da, hover = 0xdce0e8, selected = 0xccd0da,
		text = 0x474a63, text_dim = 0x64677d, text_faint = 0x808494, text_bright = 0x303246,
		accent = 0x8839ef, error = 0xcf0637, selection = 0xd4d7e1,
		current_line = 0xe6e9ef, caret = 0xbf705f, accent_text = 0x8737ee,
		syntax = {
			.None             = 0x4c4f69, .Comment   = 0x7c7f93, .Keyword     = 0x8839ef,
			.String           = 0x217d03, .Escape    = 0xb14196, .Number      = 0xbd4701,
			.Constant         = 0xbd4701, .Type      = 0x9b6006, .Function    = 0x1a62f1,
			.Variable_Builtin = 0xd20f39, .Parameter = 0xcf2c41, .Property    = 0x5161d4,
			.Namespace        = 0x9b6006, .Operator  = 0x0075a4, .Punctuation = 0x7c7f93,
			.Attribute        = 0x007a80, .Label     = 0x03788b,
		},
		ansi = {
			0x5c5f77, 0xd20f39, 0x389821, 0xbc7401, 0x1e66f5, 0xcc5aaf, 0x179299, 0xacb0be,
			0x6c6f85, 0xde293e, 0x379e2a, 0xc07c00, 0x456eff, 0xd45fb1, 0x2298a1, 0xbcc0cc,
		},
	},
	// Tokyo Night and Day (folke/tokyonight.nvim lua/tokyonight/colors)
	{
		key = "tokyo-night", name = "Tokyo Night", family = "Tokyo Night", dark = true,
		bg = 0x1a1b26, panel = 0x16161e, border = 0x292e42, hover = 0x202330, selected = 0x2b3655,
		text = 0xc0caf5, text_dim = 0x7b82ab, text_faint = 0x626a8c, text_bright = 0xdfe5ff,
		accent = 0x7aa2f7, error = 0xf7768e, selection = 0x283457,
		current_line = 0x1e202e, caret = 0xc0caf5,
		syntax = {
			.None             = 0xc0caf5, .Comment   = 0x67719c, .Keyword     = 0xbb9af7,
			.String           = 0x9ece6a, .Escape    = 0x89ddff, .Number      = 0xff9e64,
			.Constant         = 0xff9e64, .Type      = 0x2ac3de, .Function    = 0x7aa2f7,
			.Variable_Builtin = 0xf7768e, .Parameter = 0xe0af68, .Property    = 0x73daca,
			.Namespace        = 0x7dcfff, .Operator  = 0x89ddff, .Punctuation = 0x9aa5ce,
			.Attribute        = 0xe0af68, .Label     = 0x73daca,
		},
		ansi = {
			0x414868, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xa9b1d6,
			0x5d6690, 0xff899d, 0x9fe044, 0xfaba4a, 0x8db0ff, 0xc7a9ff, 0xa4daff, 0xc0caf5,
		},
	},
	{
		key = "tokyo-night-day", name = "Tokyo Night Day", family = "Tokyo Night",
		bg = 0xe1e2e7, panel = 0xd0d5e3, border = 0xc4c8da, hover = 0xc8ccdc, selected = 0xb6bfe2,
		text = 0x2c3f68, text_dim = 0x4a5995, text_faint = 0x717691, text_bright = 0x1d2b4f,
		accent = 0x0760ca, error = 0xb90245, selection = 0xb7c1e3,
		current_line = 0xd5d7df, caret = 0x3760bf, accent_text = 0x0058bd,
		syntax = {
			.None             = 0x334670, .Comment   = 0x757ca5, .Keyword     = 0x833bd8,
			.String           = 0x506d31, .Escape    = 0x006a83, .Number      = 0x9c5000,
			.Constant         = 0x9c5000, .Type      = 0x026e7e, .Function    = 0x0660ca,
			.Variable_Builtin = 0xc7004b, .Parameter = 0x7f5f31, .Property    = 0x366e66,
			.Namespace        = 0x006c91, .Operator  = 0x006a83, .Punctuation = 0x6172b0,
			.Attribute        = 0x7f5f31, .Label     = 0x366e66,
		},
		ansi = {
			0x343b58, 0xe8125b, 0x587539, 0x8c6c3e, 0x2675e1, 0x9651ee, 0x007197, 0x6172b0,
			0x68709a, 0xf42864, 0x587539, 0x8c6c3e, 0x2e7de9, 0x9854f1, 0x007197, 0x8990b3,
		},
	},
	// Dracula (draculatheme.com/spec, dracula/visual-studio-code)
	{
		key = "dracula", name = "Dracula", family = "Dracula", dark = true,
		bg = 0x282a36, panel = 0x21222c, border = 0x191a21, hover = 0x313342, selected = 0x44475a,
		text = 0xf8f8f2, text_dim = 0x9da5c8, text_faint = 0x6c7daf, text_bright = 0xffffff,
		accent = 0xbd93f9, error = 0xff5555, selection = 0x44475a,
		current_line = 0x343746, caret = 0xf8f8f2,
		syntax = {
			.None             = 0xf8f8f2, .Comment   = 0x7283b6, .Keyword     = 0xff79c6,
			.String           = 0xf1fa8c, .Escape    = 0xff79c6, .Number      = 0xbd93f9,
			.Constant         = 0xbd93f9, .Type      = 0x8be9fd, .Function    = 0x50fa7b,
			.Variable_Builtin = 0xbd93f9, .Parameter = 0xffb86c, .Property    = 0xf8f8f2,
			.Namespace        = 0x8be9fd, .Operator  = 0xff79c6, .Punctuation = 0xf8f8f2,
			.Attribute        = 0x50fa7b, .Label     = 0x8be9fd,
		},
		ansi = {
			0x44475a, 0xff5555, 0x50fa7b, 0xf1fa8c, 0xbd93f9, 0xff79c6, 0x8be9fd, 0xf8f8f2,
			0x6373a5, 0xff6e6e, 0x69ff94, 0xffffa5, 0xd6acff, 0xff92df, 0xa4ffff, 0xffffff,
		},
	},
	// Dracula's official light variant (draculatheme.com/spec)
	{
		key = "alucard", name = "Alucard (Dracula)", family = "Dracula",
		bg = 0xfffbeb, panel = 0xf4eed8, border = 0xe0d9c1, hover = 0xebe5cf, selected = 0xcfcfde,
		text = 0x1f1f1f, text_dim = 0x6c664b, text_faint = 0x8e8870, text_bright = 0x000000,
		accent = 0x644ac9, error = 0xc73626, selection = 0xcfcfde,
		current_line = 0xf6f1df, caret = 0x1f1f1f,
		syntax = {
			.None             = 0x1f1f1f, .Comment   = 0x6c664b, .Keyword     = 0xa3144d,
			.String           = 0x846e15, .Escape    = 0xa3144d, .Number      = 0x644ac9,
			.Constant         = 0x644ac9, .Type      = 0x036a96, .Function    = 0x14710a,
			.Variable_Builtin = 0x644ac9, .Parameter = 0xa34d14, .Property    = 0x1f1f1f,
			.Namespace        = 0x036a96, .Operator  = 0xa3144d, .Punctuation = 0x1f1f1f,
			.Attribute        = 0x14710a, .Label     = 0x036a96,
		},
		ansi = {
			0x1f1f1f, 0xcb3a2a, 0x14710a, 0x846e15, 0x644ac9, 0xa3144d, 0x036a96, 0x6c664b,
			0x4d4d4d, 0xd74c3d, 0x198d0c, 0x9e841a, 0x7862d0, 0xbf185a, 0x047fb4, 0x8a8468,
		},
	},
	// Rosé Pine and Dawn (rose-pine/palette, rose-pine/vscode)
	{
		key = "rose-pine", name = "Rosé Pine", family = "Rosé Pine", dark = true,
		bg = 0x191724, panel = 0x1f1d2e, border = 0x2a273f, hover = 0x26233a, selected = 0x403d52,
		text = 0xe0def4, text_dim = 0x908caa, text_faint = 0x75718d, text_bright = 0xf4f2ff,
		accent = 0xebbcba, error = 0xeb6f92, selection = 0x403d52,
		current_line = 0x21202e, caret = 0xe0def4,
		syntax = {
			.None             = 0xe0def4, .Comment   = 0x75718d, .Keyword     = 0x5293af,
			.String           = 0xf6c177, .Escape    = 0x5293af, .Number      = 0xebbcba,
			.Constant         = 0xebbcba, .Type      = 0x9ccfd8, .Function    = 0xebbcba,
			.Variable_Builtin = 0xeb6f92, .Parameter = 0xc4a7e7, .Property    = 0x9ccfd8,
			.Namespace        = 0xc4a7e7, .Operator  = 0x908caa, .Punctuation = 0x908caa,
			.Attribute        = 0xc4a7e7, .Label     = 0x9ccfd8,
		},
		ansi = {
			0x26233a, 0xeb6f92, 0x31748f, 0xf6c177, 0x9ccfd8, 0xc4a7e7, 0xebbcba, 0xe0def4,
			0x908caa, 0xeb6f92, 0x31748f, 0xf6c177, 0x9ccfd8, 0xc4a7e7, 0xebbcba, 0xe0def4,
		},
	},
	{
		key = "rose-pine-dawn", name = "Rosé Pine Dawn", family = "Rosé Pine",
		bg = 0xfaf4ed, panel = 0xfffaf3, border = 0xdfdad9, hover = 0xf2e9e1, selected = 0xdfdad9,
		text = 0x534e74, text_dim = 0x706c89, text_faint = 0x8f8b9c, text_bright = 0x3e3a5f,
		accent = 0xa95855, error = 0xa7576e, selection = 0xdfdad9,
		current_line = 0xf4ede8, caret = 0x575279, accent_text = 0xa85855,
		syntax = {
			.None             = 0x534e74, .Comment   = 0x8f8b9c, .Keyword     = 0x286983,
			.String           = 0x9d6306, .Escape    = 0x286983, .Number      = 0xa85855,
			.Constant         = 0xa85855, .Type      = 0x3a7883, .Function    = 0xa85855,
			.Variable_Builtin = 0xa7576e, .Parameter = 0x7c6694, .Property    = 0x3a7883,
			.Namespace        = 0x7c6694, .Operator  = 0x706c89, .Punctuation = 0x797593,
			.Attribute        = 0x7c6694, .Label     = 0x3a7883,
		},
		ansi = {
			0x575279, 0xb4637a, 0x286983, 0xc67d00, 0x56949f, 0x907aa9, 0xca7672, 0x9893a5,
			0x797593, 0xb4637a, 0x286983, 0xc67d00, 0x56949f, 0x907aa9, 0xca7672, 0xcecacd,
		},
	},
	// Monokai Pro and Monokai Pro Light (Monokai Pro for VS Code, monokai.pro)
	{
		key = "monokai-pro", name = "Monokai Pro", family = "Monokai Pro", dark = true,
		bg = 0x2d2a2e, panel = 0x221f22, border = 0x19181a, hover = 0x363337, selected = 0x403e41,
		text = 0xfcfcfa, text_dim = 0x939293, text_faint = 0x767477, text_bright = 0xffffff,
		accent = 0xffd866, error = 0xff6188, selection = 0x4a474b,
		current_line = 0x353236, caret = 0xfcfcfa,
		syntax = {
			.None             = 0xfcfcfa, .Comment   = 0x817f81, .Keyword     = 0xff6188,
			.String           = 0xffd866, .Escape    = 0xab9df2, .Number      = 0xab9df2,
			.Constant         = 0xab9df2, .Type      = 0x78dce8, .Function    = 0xa9dc76,
			.Variable_Builtin = 0xc1c0c0, .Parameter = 0xfc9867, .Property    = 0xfcfcfa,
			.Namespace        = 0x78dce8, .Operator  = 0xff6188, .Punctuation = 0x939293,
			.Attribute        = 0x78dce8, .Label     = 0xfcfcfa,
		},
		ansi = {
			0x403e41, 0xff6188, 0xa9dc76, 0xffd866, 0xfc9867, 0xab9df2, 0x78dce8, 0xfcfcfa,
			0x777577, 0xff6188, 0xa9dc76, 0xffd866, 0xfc9867, 0xab9df2, 0x78dce8, 0xfcfcfa,
		},
	},
	{
		key = "monokai-pro-light", name = "Monokai Pro Light", family = "Monokai Pro",
		bg = 0xfaf4f2, panel = 0xede7e5, border = 0xd3cdcc, hover = 0xe5dfdd, selected = 0xd3cdcc,
		text = 0x29242a, text_dim = 0x6b6669, text_faint = 0x898384, text_bright = 0x19151a,
		accent = 0xc07100, error = 0xc3275d, selection = 0xe0dad8,
		current_line = 0xf0eae8, caret = 0x29242a, accent_text = 0x985904,
		syntax = {
			.None             = 0x29242a, .Comment   = 0x918c8d, .Keyword     = 0xcd3365,
			.String           = 0xa46001, .Escape    = 0x7058be, .Number      = 0x7058be,
			.Constant         = 0x7058be, .Type      = 0x087993, .Function    = 0x097f51,
			.Variable_Builtin = 0x706b6e, .Parameter = 0xc4450f, .Property    = 0x29242a,
			.Namespace        = 0x087993, .Operator  = 0xcd3365, .Punctuation = 0x908b8d,
			.Attribute        = 0x087993, .Label     = 0x29242a,
		},
		ansi = {
			0x29242a, 0xe14775, 0x1c9763, 0xc07100, 0xdd5c2e, 0x7058be, 0x1c8ca8, 0x918c8e,
			0x706b6e, 0xe14775, 0x269d69, 0xcc7a0a, 0xe16032, 0x7058be, 0x1c8ca8, 0xa59fa0,
		},
	},
	// Kanagawa Wave and Lotus (rebelot/kanagawa.nvim: its palette and theme roles);
	// the brightest text, which the palette has no color for, a step beyond the text
	{
		key = "kanagawa-wave", name = "Kanagawa Wave", family = "Kanagawa", dark = true,
		bg = 0x1f1f28, panel = 0x16161d, border = 0x2e2e3b, hover = 0x2a2a37, selected = 0x2d4f67,
		text = 0xdcd7ba, text_dim = 0xc8c093, text_faint = 0x7e7f9a, text_bright = 0xece7ca,
		accent = 0x7e9cd8, error = 0xfb3c36, selection = 0x223249,
		current_line = 0x363646, caret = 0xdcd7ba,
		syntax = {
			.None             = 0xdcd7ba, .Comment   = 0x7f7e75, .Keyword     = 0xa58ec8,
			.String           = 0x98bb6c, .Escape    = 0xc0a36e, .Number      = 0xd4809b,
			.Constant         = 0xffa066, .Type      = 0x7aa89f, .Function    = 0x7e9cd8,
			.Variable_Builtin = 0xee717f, .Parameter = 0xb8b4d0, .Property    = 0xe6c384,
			.Namespace        = 0x7aa89f, .Operator  = 0xc0a36e, .Punctuation = 0x9cabca,
			.Attribute        = 0xffa066, .Label     = 0xa58ec8,
		},
		ansi = {
			0x16161d, 0xc34043, 0x76946a, 0xc0a36e, 0x7e9cd8, 0x9680b9, 0x6a9589, 0xc8c093,
			0x727169, 0xe82424, 0x98bb6c, 0xe6c384, 0x7fb4ca, 0x938aa9, 0x7aa89f, 0xdcd7ba,
		},
	},
	{
		key = "kanagawa-lotus", name = "Kanagawa Lotus", family = "Kanagawa",
		bg = 0xf2ecbc, panel = 0xdcd5ac, border = 0xd5cea3, hover = 0xe8dca1, selected = 0x9fb5c9,
		text = 0x3f3e4e, text_dim = 0x5f5c50, text_faint = 0x757281, text_bright = 0x2c2b52,
		accent = 0x4d699b, error = 0xb61517, selection = 0xc9cbd1,
		current_line = 0xe4d794, caret = 0x545464, accent_text = 0x405c8d,
		syntax = {
			.None             = 0x4c4c5c, .Comment   = 0x84837a, .Keyword     = 0x624c83,
			.String           = 0x4e662c, .Escape    = 0x705c38, .Number      = 0x974261,
			.Constant         = 0x924d02, .Type      = 0x446560, .Function    = 0x445f91,
			.Variable_Builtin = 0xb22941, .Parameter = 0x5b55a1, .Property    = 0x66602e,
			.Namespace        = 0x446560, .Operator  = 0x705c38, .Punctuation = 0x4d8ba1,
			.Attribute        = 0x924d02, .Label     = 0x624c83,
		},
		ansi = {
			0x1f1f28, 0xc84053, 0x667f45, 0x77713f, 0x4d699b, 0xb35b79, 0x597b75, 0x545464,
			0x88877e, 0xd7474b, 0x6d905e, 0x836f4a, 0x5e8ab6, 0x624c83, 0x5e857a, 0x43436c,
		},
	},
	// Everforest Dark and Light, medium contrast (sainnhe/everforest: its palette and
	// highlight groups); the brightest text a step beyond the text
	{
		key = "everforest-dark", name = "Everforest Dark", family = "Everforest", dark = true,
		bg = 0x2d353b, panel = 0x232a2e, border = 0x4f585e, hover = 0x343f44, selected = 0x475258,
		text = 0xd3c6aa, text_dim = 0x9da9a0, text_faint = 0x808a7e, text_bright = 0xe7d9bd,
		accent = 0xa7c080, error = 0xe67e80, selection = 0x563c4a,
		current_line = 0x343f44, caret = 0xd3c6aa,
		syntax = {
			.None             = 0xd3c6aa, .Comment   = 0x859289, .Keyword     = 0xe98082,
			.String           = 0x83c092, .Escape    = 0xa7c080, .Number      = 0xd699b6,
			.Constant         = 0xd699b6, .Type      = 0xdbbc7f, .Function    = 0xa7c080,
			.Variable_Builtin = 0xd699b6, .Parameter = 0xd3c6aa, .Property    = 0x7fbbb3,
			.Namespace        = 0xdbbc7f, .Operator  = 0xe69875, .Punctuation = 0xd3c6aa,
			.Attribute        = 0xd699b6, .Label     = 0xe69875,
		},
		ansi = {
			0x475258, 0xe67e80, 0xa7c080, 0xdbbc7f, 0x7fbbb3, 0xd699b6, 0x83c092, 0xd3c6aa,
			0x737f85, 0xe67e80, 0xa7c080, 0xdbbc7f, 0x7fbbb3, 0xd699b6, 0x83c092, 0xd3c6aa,
		},
	},
	{
		key = "everforest-light", name = "Everforest Light", family = "Everforest",
		bg = 0xfdf6e3, panel = 0xefebd4, border = 0xe0dcc7, hover = 0xe6e2cc, selected = 0xdad6c2,
		text = 0x424f57, text_dim = 0x5f6e5e, text_faint = 0x80897a, text_bright = 0x2d3a41,
		accent = 0x69780f, error = 0xcb262d, selection = 0xdddfbb,
		current_line = 0xf4f0d9, caret = 0x5c6a72, accent_text = 0x637015,
		syntax = {
			.None             = 0x49565e, .Comment   = 0x869284, .Keyword     = 0xd43135,
			.String           = 0x0e815c, .Escape    = 0x69780f, .Number      = 0xb74496,
			.Constant         = 0xb74496, .Type      = 0x936a0c, .Function    = 0x69780f,
			.Variable_Builtin = 0xb74496, .Parameter = 0x5c6a72, .Property    = 0x1478a8,
			.Namespace        = 0x936a0c, .Operator  = 0xb55501, .Punctuation = 0x5c6a72,
			.Attribute        = 0xb74496, .Label     = 0xb55501,
		},
		ansi = {
			0x5c6a72, 0xef4c4b, 0x7d8f00, 0xad7e1d, 0x338ebf, 0xd05bac, 0x2ca076, 0xe6e2cc,
			0x5c6a72, 0xf85552, 0x859715, 0xb98512, 0x3a94c5, 0xd964b5, 0x2ca076, 0xe6e2cc,
		},
	},
	// Ayu Dark and Light (ayu-theme/vscode-ayu, made from ayu-theme/ayu-colors), its
	// translucent colors composited over what they are drawn on
	{
		key = "ayu-dark", name = "Ayu Dark", family = "Ayu", dark = true,
		bg = 0x10141c, panel = 0x0d1017, border = 0x222630, hover = 0x1c212b, selected = 0x1f242e,
		text = 0xbfbdb6, text_dim = 0x747e94, text_faint = 0x5a6274, text_bright = 0xfcf8ec,
		accent = 0xe6b450, error = 0xd95757, selection = 0x193155,
		current_line = 0x161a24, caret = 0xe6b450,
		syntax = {
			.None             = 0xbfbdb6, .Comment   = 0x5a6673, .Keyword     = 0xff8f40,
			.String           = 0xaad94c, .Escape    = 0x95e6cb, .Number      = 0xd2a6ff,
			.Constant         = 0xd2a6ff, .Type      = 0x59c2ff, .Function    = 0xffb454,
			.Variable_Builtin = 0x39bae6, .Parameter = 0xd2a6ff, .Property    = 0xf07178,
			.Namespace        = 0x59c2ff, .Operator  = 0xf29668, .Punctuation = 0x8a8a88,
			.Attribute        = 0xe6c08a, .Label     = 0xe6c08a,
		},
		ansi = {
			0x1b1f29, 0xf06b73, 0x70bf56, 0xfdb04c, 0x4fbfff, 0xd0a1ff, 0x93e2c8, 0xc7c7c7,
			0x686868, 0xf07178, 0xaad94c, 0xffb454, 0x59c2ff, 0xd2a6ff, 0x95e6cb, 0xffffff,
		},
	},
	{
		key = "ayu-light", name = "Ayu Light", family = "Ayu",
		bg = 0xfcfcfc, panel = 0xf8f9fa, border = 0xe3e6e9, hover = 0xe4e7eb, selected = 0xe1e4e8,
		text = 0x51565b, text_dim = 0x687384, text_faint = 0x8c9197, text_bright = 0x020a12,
		accent = 0xca7f1f, error = 0xd13b3f, selection = 0xd6e3f5,
		current_line = 0xf0f1f3, caret = 0xc47a16, accent_text = 0xa26517,
		syntax = {
			.None             = 0x53585c, .Comment   = 0x919295, .Keyword     = 0xb85a0f,
			.String           = 0x5e7f00, .Escape    = 0x078464, .Number      = 0x8b63b3,
			.Constant         = 0x8b63b3, .Type      = 0x0b7cb1, .Function    = 0x9a6b0a,
			.Variable_Builtin = 0x0c7e9d, .Parameter = 0x8b63b3, .Property    = 0xc64b4e,
			.Namespace        = 0x0b7cb1, .Operator  = 0xab6052, .Punctuation = 0x8c9093,
			.Attribute        = 0xa96410, .Label     = 0xa96410,
		},
		ansi = {
			0x000000, 0xea6567, 0x50a220, 0xbe8510, 0x1099da, 0xa176cb, 0x2ca480, 0xc7c7c7,
			0x686868, 0xe96b6b, 0x779f00, 0xc18710, 0x0e9bdd, 0xa37acc, 0x2ba580, 0xd1d1d1,
		},
	},
	// Night Owl and Light Owl (sdras/night-owl-vscode-theme)
	{
		key = "night-owl", name = "Night Owl", family = "Night Owl", dark = true,
		bg = 0x011627, panel = 0x01111d, border = 0x122d42, hover = 0x0e293f, selected = 0x14324b,
		text = 0xd6deeb, text_dim = 0x89a4bb, text_faint = 0x4d677c, text_bright = 0xffffff,
		accent = 0x7e57c2, error = 0xef5350, selection = 0x1d3b53,
		current_line = 0x072435, caret = 0x80a4c2, accent_text = 0xc792ea,
		syntax = {
			.None             = 0xd6deeb, .Comment   = 0x637777, .Keyword     = 0xc792ea,
			.String           = 0xecc48d, .Escape    = 0xf78c6c, .Number      = 0xf78c6c,
			.Constant         = 0xff5874, .Type      = 0xffcb8b, .Function    = 0x82aaff,
			.Variable_Builtin = 0x7fdbca, .Parameter = 0xd7dbe0, .Property    = 0xbaebe2,
			.Namespace        = 0xc5e478, .Operator  = 0x7fdbca, .Punctuation = 0xd6deeb,
			.Attribute        = 0xc5e478, .Label     = 0x7fdbca,
		},
		ansi = {
			0x011627, 0xef5350, 0x22da6e, 0xc5e478, 0x82aaff, 0xc792ea, 0x21c7a8, 0xffffff,
			0x636262, 0xef5350, 0x22da6e, 0xffeb95, 0x82aaff, 0xc792ea, 0x7fdbca, 0xffffff,
		},
	},
	{
		key = "light-owl", name = "Light Owl", family = "Night Owl",
		bg = 0xfbfbfb, panel = 0xf0f0f0, border = 0xd9d9d9, hover = 0xe0e7ea, selected = 0xcadeee,
		text = 0x403f53, text_dim = 0x527189, text_faint = 0x778e99, text_bright = 0x111111,
		accent = 0x1d9a90, error = 0xcb3233, selection = 0xe0e0e0,
		current_line = 0xf0f0f0, caret = 0x778e99, accent_text = 0x157a72,
		syntax = {
			.None             = 0x403f53, .Comment   = 0x8b92a3, .Keyword     = 0x994cc3,
			.String           = 0xb65655, .Escape    = 0xaa0982, .Number      = 0xaa0982,
			.Constant         = 0xbb5353, .Type      = 0x111111, .Function    = 0x4370d0,
			.Variable_Builtin = 0x1c8084, .Parameter = 0x403f53, .Property    = 0x1c8084,
			.Namespace        = 0x4370d0, .Operator  = 0x1c8084, .Punctuation = 0x403f53,
			.Attribute        = 0x4370d0, .Label     = 0x1c8084,
		},
		ansi = {
			0x403f53, 0xde3d3b, 0x08916a, 0xa98518, 0x278dd6, 0xd6438a, 0x2aa298, 0x93a1a1,
			0x403f53, 0xde3d3b, 0x08916a, 0xb38c10, 0x288ed7, 0xd6438a, 0x2aa298, 0x93a1a1,
		},
	},
	// Vitesse Dark and Light (antfu/vscode-theme-vitesse), its translucent colors
	// composited over what they are drawn on; panels on its input and list color, and
	// the light theme's brightest text a step beyond the text
	{
		key = "vitesse-dark", name = "Vitesse Dark", family = "Vitesse", dark = true,
		bg = 0x121212, panel = 0x181818, border = 0x252525, hover = 0x1f1f1f, selected = 0x292929,
		text = 0xcecabe, text_dim = 0x888783, text_faint = 0x666462, text_bright = 0xdbd7ca,
		accent = 0x4d9375, error = 0xcb7676, selection = 0x282828,
		current_line = 0x181818, caret = 0xdbd7ca,
		syntax = {
			.None             = 0xcecabe, .Comment   = 0x687668, .Keyword     = 0x4d9375,
			.String           = 0xc98a7d, .Escape    = 0xc99076, .Number      = 0x4c9a91,
			.Constant         = 0xc99076, .Type      = 0x5da994, .Function    = 0x80a665,
			.Variable_Builtin = 0xc99076, .Parameter = 0xcecabe, .Property    = 0xb8a965,
			.Namespace        = 0xdb889a, .Operator  = 0xcb7676, .Punctuation = 0x666666,
			.Attribute        = 0xbd976a, .Label     = 0xbd976a,
		},
		ansi = {
			0x393a34, 0xcb7676, 0x4d9375, 0xe6cc77, 0x6394bf, 0xd9739f, 0x5eaab5, 0xdbd7ca,
			0x777777, 0xcb7676, 0x4d9375, 0xe6cc77, 0x6394bf, 0xd9739f, 0x5eaab5, 0xffffff,
		},
	},
	{
		key = "vitesse-light", name = "Vitesse Light", family = "Vitesse",
		bg = 0xffffff, panel = 0xf7f7f7, border = 0xe9e9e9, hover = 0xefefef, selected = 0xe1e1e1,
		text = 0x393a34, text_dim = 0x71716f, text_faint = 0x8f8f8d, text_bright = 0x252620,
		accent = 0x1c6b48, error = 0xab5959, selection = 0xe4e4e4,
		current_line = 0xf7f7f7, caret = 0x393a34,
		syntax = {
			.None             = 0x393a34, .Comment   = 0x8b988b, .Keyword     = 0x1e754f,
			.String           = 0xad6252, .Escape    = 0xa65e2b, .Number      = 0x2f798a,
			.Constant         = 0xa65e2b, .Type      = 0x1f8478, .Function    = 0x558235,
			.Variable_Builtin = 0xa65e2b, .Parameter = 0x393a34, .Property    = 0x887514,
			.Namespace        = 0xb05a78, .Operator  = 0xab5959, .Punctuation = 0x949494,
			.Attribute        = 0x9e6c37, .Label     = 0x9e6c37,
		},
		ansi = {
			0x121212, 0xab5959, 0x1e754f, 0xa68e16, 0x296aa3, 0xa13865, 0x2993a3, 0xdbd7ca,
			0x949494, 0xab5959, 0x1e754f, 0xac9320, 0x296aa3, 0xa13865, 0x2993a3, 0xdddddd,
		},
	},
}

// The theme keys, for the setting's allowed values
THEME_NAMES: [len(THEMES)]string

theme: Theme


@(init, private = "file")
init_themes :: proc "contextless" () {
	for spec, i in THEMES do THEME_NAMES[i] = spec.key
	theme = theme_from_spec(THEMES[0])
}


theme_index :: proc(key: string) -> (int, bool) {
	for spec, i in THEMES {
		if spec.key == key do return i, true
	}
	return 0, false
}


theme_by_name :: proc(key: string) -> Theme {
	i, _ := theme_index(key)
	return theme_from_spec(THEMES[i])
}


rgb :: proc "contextless" (c: u32) -> clay.Color {
	return {f32(c >> 16 & 0xff), f32(c >> 8 & 0xff), f32(c & 0xff), 255}
}


theme_from_spec :: proc "contextless" (s: Theme_Spec) -> (t: Theme) {
	t = {
		bg           = rgb(s.bg),
		panel        = rgb(s.panel),
		statusbar    = rgb(s.panel),
		border       = rgb(s.border),
		hover        = rgb(s.hover),
		selected     = rgb(s.selected),
		text         = rgb(s.text),
		text_dim     = rgb(s.text_dim),
		text_faint   = rgb(s.text_faint),
		text_bright  = rgb(s.text_bright),
		gutter       = rgb(s.bg),
		accent       = rgb(s.accent),
		accent_text  = rgb(s.accent_text != 0 ? s.accent_text : s.accent),
		error        = rgb(s.error),
		selection    = rgb(s.selection),
		current_line = rgb(s.current_line),
		caret        = rgb(s.caret),
		backdrop     = s.dark ? {0, 0, 0, 110} : {27, 31, 36, 60},
	}
	for c, h in s.syntax do t.syntax[h] = rgb(c)
	for c, i in s.ansi do t.ansi[i] = rgb(c)

	// Button labels: the background or the brightest text, whichever reads better
	t.on_accent = label_on(t.accent, t.bg, t.text_bright)
	t.on_error = label_on(t.error, t.bg, t.text_bright)
	t.accent_hover = hover_fill(t.accent, t.on_accent)
	t.error_hover = hover_fill(t.error, t.on_error)

	// A different hue from the selection, which marks the current match; light
	// enough that the text over it keeps its contrast, on the caret's line too
	t.find_match = match_tint(t, t.ansi[3], s.dark ? 45 : 70)

	// The word at the caret elsewhere, matching brackets, rulers: quieter than
	// the selection and the text
	t.word_match = mix(t.bg, t.selection, 0.7)
	t.bracket_match = mix(t.current_line, t.text, 0.11) // the caret's is on its line
	t.ruler = mix(t.bg, t.text, 0.12)

	// Rendered Markdown
	t.md_code_bg = mix(t.bg, t.text, s.dark ? 0.07 : 0.05)
	t.md_mark_bg = t.ansi[3]
	t.md_mark_bg.a = s.dark ? 50 : 90
	t.md_heading = t.text_bright
	t.md_link = t.accent_text
	t.md_marker = t.text_faint
	t.md_rule = mix(t.bg, t.text, 0.22)

	// Git: green, yellow, red, blue and magenta from the terminal's colors, as
	// letters readable on a hovered or selected row
	green, red := t.ansi[2], t.ansi[1]
	t.git_added = on_rows(t, green, s.dark)
	t.git_modified = on_rows(t, t.ansi[3], s.dark)
	t.git_deleted = on_rows(t, red, s.dark)
	t.git_renamed = on_rows(t, t.ansi[4], s.dark)
	t.git_conflict = on_rows(t, t.ansi[5], s.dark)

	// Diffs: a tint behind changed lines, a stronger one behind the changed words
	added_line: f32 = s.dark ? 0.14 : 0.15
	removed_line: f32 = s.dark ? 0.14 : 0.13
	t.diff_added = mix(t.bg, green, added_line)
	t.diff_removed = mix(t.bg, red, removed_line)
	t.diff_added_word = word_tint(t, green, 0.32, added_line)
	t.diff_removed_word = word_tint(t, red, s.dark ? 0.32 : 0.28, removed_line)
	t.diff_filler = mix(t.bg, t.text, s.dark ? 0.035 : 0.045)
	return
}


// A translucent tint behind search matches: the most opaque, up to `most`, that
// keeps every syntax color readable over it, on the background and on the
// caret's line, and no fainter than MATCH_LEAST
@(private = "file")
match_tint :: proc "contextless" (t: Theme, tint: clay.Color, most: f32) -> clay.Color {
	out := tint
	for a := most; a > MATCH_LEAST; a -= 1 {
		out.a = a
		on_bg := syntax_reads_on(t, composite(t.bg, out))
		on_line := syntax_reads_on(t, composite(t.current_line, out))
		if on_bg && on_line {
			return out
		}
	}
	out.a = MATCH_LEAST
	return out
}

@(private = "file")
MATCH_LEAST :: 30


// A translucent color over an opaque one, opaque
@(private = "file")
composite :: proc "contextless" (base, top: clay.Color) -> clay.Color {
	return mix(base, top, top.a / 255)
}


// An accent or error fill under the pointer: a step away from its label, so the
// label reads at least as well
@(private = "file")
hover_fill :: proc "contextless" (fill, label: clay.Color) -> clay.Color {
	away := luminance(label) < luminance(fill) ? WHITE : BLACK
	return mix(fill, away, 0.12)
}

@(private = "file")
WHITE :: clay.Color{255, 255, 255, 255}

@(private = "file")
BLACK :: clay.Color{0, 0, 0, 255}


// A status color made light enough (dark themes) or deep enough (light ones) to
// read on a hovered or selected row, in OKLab lightness so its hue stays
@(private = "file")
on_rows :: proc "contextless" (t: Theme, c: clay.Color, dark: bool) -> clay.Color {
	if reads_on_rows(t, c) do return c

	lightness := to_oklab(c).x
	step: f32 = dark ? 0.01 : -0.01
	out := c
	for _ in 0 ..< 60 {
		lightness += step
		out = with_lightness(c, lightness)
		if reads_on_rows(t, out) do break
	}
	return out
}


@(private = "file")
reads_on_rows :: proc "contextless" (t: Theme, c: clay.Color) -> bool {
	floor := SECONDARY_FLOOR.highlight
	return contrast_ratio(c, t.hover) >= floor && contrast_ratio(c, t.selected) >= floor
}


// The strongest tint from `most` down that keeps every syntax color readable
// over it, and never as faint as the changed line's tint under it
@(private = "file")
word_tint :: proc "contextless" (t: Theme, tint: clay.Color, most, line: f32) -> clay.Color {
	least := line + 0.05
	for f := most; f > least; f -= 0.01 {
		c := mix(t.bg, tint, f)
		if syntax_reads_on(t, c) do return c
	}
	return mix(t.bg, tint, least)
}


@(private = "file")
syntax_reads_on :: proc "contextless" (t: Theme, surface: clay.Color) -> bool {
	for c, h in t.syntax {
		if contrast_ratio(c, surface) < syntax_floor(h).highlight do return false
	}
	return true
}


// --- Contrast ---

// Contrast floors, as WCAG 2 ratios, with one for text on the theme's own surfaces
// (bg, panel) and a step lower for text on a highlight (a hovered or selected row,
// the current line, a code block, a selection, a diff line, a search match).
// Body text is read for hours, so it gets AAA (7:1). Secondary text, syntax colors
// and links get AA (4.5:1). Faint text (line numbers, counts, hints), the muted
// syntax roles (comments, punctuation) and status letters get 3:1, WCAG's floor
// for large text and controls: themes mute them on purpose, and 3:1 still reads.
// theme_test.odin holds every theme to them; derived colors are made to meet them
Floor :: struct {
	base:      f32,
	highlight: f32,
}

BODY_FLOOR      :: Floor{7, 4.5}
SECONDARY_FLOOR :: Floor{4.5, 3}
FAINT_FLOOR     :: Floor{3, 2.2}


// What a syntax color is held to: plain code is body text, comments and
// punctuation are muted on purpose
syntax_floor :: proc "contextless" (h: syntax.Highlight) -> Floor {
	#partial switch h {
	case .None:                  return BODY_FLOOR
	case .Comment, .Punctuation: return FAINT_FLOOR
	}
	return SECONDARY_FLOOR
}


// a + (b - a) * f, opaque
mix :: proc "contextless" (a, b: clay.Color, f: f32) -> clay.Color {
	return {a.r + (b.r - a.r) * f, a.g + (b.g - a.g) * f, a.b + (b.b - a.b) * f, 255}
}


// Whichever of two colors contrasts more with a fill
@(private = "file")
label_on :: proc "contextless" (fill, a, b: clay.Color) -> clay.Color {
	return contrast_ratio(a, fill) >= contrast_ratio(b, fill) ? a : b
}


// WCAG 2 relative luminance of an opaque color
luminance :: proc "contextless" (c: clay.Color) -> f32 {
	return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
}


// WCAG 2 contrast ratio, 1 to 21
contrast_ratio :: proc "contextless" (a, b: clay.Color) -> f32 {
	la, lb := luminance(a), luminance(b)
	return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}


// An sRGB channel (0..255) as linear light
@(private)
linear :: proc "contextless" (v: f32) -> f32 {
	x := v / 255
	if x <= 0.04045 do return x / 12.92
	return math.pow((x + 0.055) / 1.055, 2.4)
}


// Linear light as an sRGB channel (0..255), clamped
@(private = "file")
gamma :: proc "contextless" (x: f32) -> f32 {
	v := x <= 0.0031308 ? x * 12.92 : 1.055 * math.pow(x, 1.0 / 2.4) - 0.055
	return clamp(v, 0, 1) * 255
}


// An opaque sRGB color in Björn Ottosson's OKLab: lightness, a, b
@(private)
to_oklab :: proc "contextless" (c: clay.Color) -> [3]f32 {
	r, g, b := linear(c.r), linear(c.g), linear(c.b)
	l := math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
	m := math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
	s := math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)

	return {
		0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
		1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
		0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
	}
}


// OKLab back to sRGB linear light, unclamped (outside 0..1 when out of gamut)
@(private = "file")
oklab_linear :: proc "contextless" (lab: [3]f32) -> [3]f32 {
	l := lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z
	m := lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z
	s := lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z
	l, m, s = l * l * l, m * m * m, s * s * s

	return {
		4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
		-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
		-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
	}
}


// A color at another OKLab lightness, its hue kept and its chroma too where the
// sRGB gamut allows
@(private = "file")
with_lightness :: proc "contextless" (c: clay.Color, lightness: f32) -> clay.Color {
	lab := to_oklab(c)
	lab.x = lightness

	// Less chroma until it fits
	rgb: [3]f32
	for _ in 0 ..< 24 {
		rgb = oklab_linear(lab)
		if in_gamut(rgb) do break
		lab.y *= 0.92
		lab.z *= 0.92
	}
	return {gamma(rgb.x), gamma(rgb.y), gamma(rgb.z), c.a}
}


@(private = "file")
in_gamut :: proc "contextless" (rgb: [3]f32) -> bool {
	for v in rgb {
		if v < -0.0005 || v > 1.0005 {
			return false
		}
	}
	return true
}
