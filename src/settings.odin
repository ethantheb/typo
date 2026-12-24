package editor

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "lsp"
import "savefile"
import "term"
import "toml"
import sdl "../vendor/sdl3"
import "gfx"
import "langs"
import "owned"
import "textedit"

// Settings, in two layers of TOML: the user's settings.toml in the per-user
// config directory (%APPDATA%\typo\settings.toml on Windows, or TYPO_SETTINGS
// if set), and over it the open project's .typo/settings.toml, where a value
// set wins for that project (project.odin). The values in effect, read through
// g.settings, are worked out from the two (settings_resolve). Keybindings and
// language servers' tables are the user's only, as are the settings
// project_policy says. A change made in typo is edited into its file in place,
// only the keys it changed (settings_file.odin), and a file edited by hand is
// read again; after startup both files are read and written on the config
// thread (config_io.odin).
//
// Each setting is described once in SETTINGS; loading, saving, resetting and
// the settings window all work from that table


Settings :: struct {
	using values:      Setting_Values, // in effect: the project's over the user's
	user:              Setting_Values, // settings.toml's
	project:           Setting_Layer,  // the open project's .typo/settings.toml
	bindings:          Bindings,
	terminal_commands: bit_set[Command], // work while a terminal has focus
	servers:           [dynamic]langs.Server_Override, // [lsp.<name>] tables
	plugins:           Plugin_Settings, // [plugins] and [plugins.<name>] tables

	path:              string, // settings.toml
	error:             string, // problem with settings.toml as last read, or ""
	project_error:     string, // likewise for the project's
	files:             [Settings_Scope]Settings_File, // each layer's file, as last read or written
}

// A value for each setting in SETTINGS (strings owned)
Setting_Values :: struct {
	restore_session:      bool,
	keep_unsaved:         bool, // copies of unsaved text, for after a crash (unsaved_copies.odin)
	ask_above_mb:         int, // a larger file is asked about before it is read; 0 = never
	theme:                string,
	ui_font:              string,
	sidebar_side:         string, // "left" or "right" of the panes
	font_family:          string,
	font_size:            int,
	font_weight:          int,
	line_height:          f64, // times the font size
	letter_spacing:       f64, // logical pixels
	animated_caret:       bool, // carets move to where they go (gfx/caret_motion.odin)
	caret_trail:          f64,  // 0..1: from a short slide to a long trail
	auto_close:           bool, // typing pairs of brackets and quotes
	insert_spaces:        bool, // indent with spaces (unless the file indents otherwise)
	indent_size:          int,  // spaces a level takes with insert_spaces
	detect_indentation:   bool, // a file indents as its lines do
	trim_whitespace:      bool, // saving trims spaces at lines' ends
	final_newline:        bool, // saving ends the file with a line break
	rulers:               string, // columns marked with a line: ", "-separated
	highlight_words:      bool,   // the selected text is marked where else it is
	highlight_brackets:   bool,   // the bracket beside the caret and its match marked
	smooth_scroll:        bool,
	scroll_lines:         int, // a wheel notch, in files and diffs (lists in proportion)
	touchpad_speed:       f64, // a touchpad's scrolling, times the system's
	text_contrast:        f64,
	text_antialiasing:    string, // "auto", "subpixel" or "grayscale"
	terminal_shell:       string, // "" = platform default
	bundled_conpty:       bool,   // Windows only
	terminal_backend:     string, // new terminals: "local" or "herdr" (herdr-core)
	terminal_smooth:      bool,   // terminal_scroll eases and shifts by part rows
	terminal_lines:       int,    // a wheel notch through a terminal's history
	terminal_touchpad:    f64,    // a touchpad's scrolling in terminals, times the system's
	renderer:             string, // SDL render backend; applies on restart
	show_fps:             bool,
	markdown_view:        string, // "rendered" or "text"
	markdown_font:        string,
	markdown_font_size:   int,
	markdown_line_height: f64, // times the font size
	markdown_max_width:   int, // logical pixels; 0 = the pane's width
	words:                string, // word completions: "fallback", "enabled" or "disabled"
	words_min_length:     int,    // a word typed this long gets word completions
	words_in_text_files:  bool,   // also in Markdown and plain text files
	lsp_fetch_timeout:    int,    // ms the server has before words show; 0 = no limit
	lsp_enabled:          bool,
	lsp_hover_delay:      int, // ms; 0 = no hover on the pointer
	recent_files:         int, // unpinned files under RECENT in the sidebar

	// What typo ctl may do, by who asks (control_permissions.odin): "allow",
	// "ask" or "deny"
	permissions:          [Control_Origin][Permission]string,
}

// The values a project's settings file sets
Setting_Layer :: struct {
	values: Setting_Values, // those in `set`
	set:    bit_set[Setting],
}

// Which layer the settings window shows and changes
Settings_Scope :: enum {
	User,
	Project,
}

// In the order the settings window and settings.toml list them, section by
// section
Setting :: enum {
	// General
	Restore_Session,
	Keep_Unsaved,
	Recent_Files,
	Ask_Above_Mb,

	// Appearance
	Theme,
	Ui_Font,
	Sidebar_Side,
	Font_Family, // the monospace font, under its own heading
	Font_Size,
	Font_Weight,
	Line_Height,
	Letter_Spacing,
	Animated_Caret, // under its own heading
	Caret_Trail,
	Text_Contrast, // under its own heading
	Text_Antialiasing,

	// Editing
	Auto_Close,
	Insert_Spaces,
	Indent_Size,
	Detect_Indentation,
	Trim_Whitespace,
	Final_Newline,
	Rulers,
	Highlight_Words,
	Highlight_Brackets,

	// Scrolling
	Smooth_Scroll,
	Scroll_Lines,
	Touchpad_Speed,
	Terminal_Smooth,
	Terminal_Lines,
	Terminal_Touchpad,

	// Markdown
	Markdown_View,
	Markdown_Font,
	Markdown_Font_Size,
	Markdown_Line_Height,
	Markdown_Max_Width,

	// Terminal
	Terminal_Shell,
	Terminal_Backend,
	Bundled_Conpty,

	// Completions
	Words,
	Words_Min_Length,
	Words_In_Text_Files,
	Lsp_Fetch_Timeout,

	// Language servers
	Lsp_Enabled,
	Lsp_Hover_Delay,

	// Permissions
	Agent_Look,
	Agent_Open,
	Agent_Close,
	Agent_Run,
	Agent_Restart,
	Terminal_Look, // programs in terminals, under their own heading
	Terminal_Open,
	Terminal_Close,
	Terminal_Run,
	Terminal_Restart,

	// Advanced
	Renderer,
	Show_Fps,
}

// Sections of settings.toml, and the settings window's categories, in order
Section :: enum u8 {
	General,
	Appearance,
	Editing,
	Scrolling,
	Markdown,
	Terminal,
	Completions,
	Language_Servers,
	Plugins,
	Permissions,
	Keybindings,
	Advanced,
}

// Each section's table in settings.toml
SECTION_KEYS := [Section]string {
	.General          = "general",
	.Appearance       = "appearance",
	.Editing          = "editing",
	.Scrolling        = "scrolling",
	.Markdown         = "markdown",
	.Terminal         = "terminal",
	.Completions      = "completions",
	.Language_Servers = "lsp",
	.Plugins          = PLUGINS_SECTION,
	.Permissions      = "permissions",
	.Keybindings      = "keybindings",
	.Advanced         = "advanced",
}

// Each section's title in the settings window
SECTION_TITLES := [Section]string {
	.General          = "General",
	.Appearance       = "Appearance",
	.Editing          = "Editing",
	.Scrolling        = "Scrolling",
	.Markdown         = "Markdown",
	.Terminal         = "Terminal",
	.Completions      = "Completions",
	.Language_Servers = "Language servers",
	.Plugins          = "Plugins",
	.Permissions      = "Permissions",
	.Keybindings      = "Keybindings",
	.Advanced         = "Advanced",
}

// Where settings that moved were read before, still read when the new place
// is missing
MOVED_SETTINGS := #partial [Setting]string {
	.Font_Family       = "font.family",
	.Font_Size         = "font.size",
	.Font_Weight       = "font.weight",
	.Line_Height       = "font.line_height",
	.Letter_Spacing    = "font.letter_spacing",
	.Smooth_Scroll     = "appearance.smooth_scroll",
	.Scroll_Lines      = "appearance.scroll_lines",
	.Touchpad_Speed    = "appearance.touchpad_speed",
	.Terminal_Smooth   = "terminal.smooth_scroll",
	.Terminal_Lines    = "terminal.scroll_lines",
	.Terminal_Touchpad = "terminal.touchpad_speed",
}

// SETTINGS is constant data, so it costs nothing at startup and LLVM doesn't
// warn about its size: choices are slice literals and picks are `when`, as a
// slice of a global array or a `?:` would make the whole table run at startup
Setting_Info :: struct {
	key:         string, // within the section in settings.toml
	name:        string, // in the settings window; "" = only in settings.toml
	description: string,
	keywords:    string, // extra search terms
	default:     union {bool, int, f64, string},
	choices:     []string, // allowed values of a string setting; nil = any text
	min, max:    f64,      // range of a number setting
	step:        f64,      // of a number setting in the settings window; 0 = 1
	section:     Section,
	heading:     string, // starts a group under this subheading (to the next one)
	picker:      bool, // a string setting chosen from a list (see settings_ui.odin)
	slider:      bool, // a number setting dragged along a track, shown as a percentage
}

SETTINGS := [Setting]Setting_Info {
	.Theme = {
		section     = .Appearance,
		key         = "theme",
		name        = "Theme",
		description = "Colors for the whole window.",
		keywords    = "dark light mode colors color scheme",
		default     = gfx.DEFAULT_THEME,
		picker      = true,
	},
	.Ui_Font = {
		section     = .Appearance,
		key         = "ui_font",
		name        = "Interface font",
		description = "For the sidebar, menus and dialogs.",
		keywords    = "font family typeface ui interface sidebar menu",
		default     = gfx.BUNDLED_MD_FAMILY,
		picker      = true,
	},
	.Restore_Session = {
		section     = .General,
		key         = "restore_session",
		name        = "Restore projects",
		description = "Reopen the last project, with its files and terminals.",
		keywords    = "startup reopen workspace panes session project",
		default     = true,
	},
	.Keep_Unsaved = {
		section     = .General,
		key         = "keep_unsaved",
		name        = "Keep unsaved changes",
		description = "Copies them to a folder on this computer, to offer them after a crash.",
		keywords    = "crash recovery recover restore backup hot exit autosave lost copy",
		default     = true,
	},
	.Recent_Files = {
		section     = .General,
		key         = "recent_files",
		name        = "Recent files",
		description = "How many the sidebar lists under RECENT. Pinned files always show.",
		keywords    = "sidebar recent history pinned files",
		default     = int(5),
		min         = 0,
		max         = 20,
	},
	.Ask_Above_Mb = {
		section     = .General,
		key         = "ask_above_mb",
		name        = "Ask before opening files larger than",
		description = "In megabytes. 0 never asks.",
		keywords    = "large big huge file size memory open warning",
		default     = int(256),
		min         = 0,
		max         = 65536,
		step        = 64,
	},
	.Smooth_Scroll = {
		section     = .Scrolling,
		key         = "smooth",
		name        = "Smooth scrolling",
		description = "Animate scrolling in files and lists.",
		keywords    = "scroll animation wheel touchpad trackpad",
		default     = true,
	},
	.Scroll_Lines = {
		section     = .Scrolling,
		key         = "lines",
		name        = "Lines per wheel notch",
		description = "How far one notch of the mouse wheel scrolls.",
		keywords    = "scroll speed wheel mouse",
		default     = int(WHEEL_LINES),
		min         = 1,
		max         = 20,
	},
	.Touchpad_Speed = {
		section     = .Scrolling,
		key         = "touchpad_speed",
		name        = "Touchpad speed",
		description = "1 is the system's speed.",
		keywords    = "scroll speed touchpad trackpad precision",
		default     = f64(1),
		min         = 0.25,
		max         = 4,
		step        = 0.25,
	},
	.Text_Contrast = {
		section     = .Appearance,
		heading     = "Text rendering",
		key         = "text_contrast",
		name        = "Text contrast",
		description = "Higher makes thin or small text look more solid.",
		keywords    = "font smoothing antialiasing gamma thin dim weight sharp",
		default     = f64(0.5),
		min         = 0,
		max         = 4,
		step        = 0.25,
	},
	.Text_Antialiasing = {
		section     = .Appearance,
		key         = "text_antialiasing",
		name        = "Text antialiasing",
		description = "Try Grayscale if letters have colored edges.",
		keywords    = "cleartype lcd subpixel grayscale smoothing sharp blurry font",
		default     = "auto",
		choices     = []string{"auto", "subpixel", "grayscale"},
	},
	.Sidebar_Side = {
		section     = .Appearance,
		key         = "sidebar_side",
		name        = "Sidebar side",
		description = "Which side the sidebar is on.",
		keywords    = "sidebar explorer tree files position location left right",
		default     = "left",
		choices     = []string{"left", "right"},
	},
	.Font_Family = {
		section     = .Appearance,
		heading     = "Monospace font",
		key         = "editor_font",
		name        = "Monospace font",
		description = "For the editor and terminals.",
		keywords    = "editor terminal font family typeface code",
		default     = gfx.BUNDLED_FAMILY,
		picker      = true,
	},
	.Font_Size = {
		section     = .Appearance,
		key         = "editor_font_size",
		name        = "Font size",
		description = "Text size in the editor and terminals.",
		keywords    = "font text zoom",
		default     = int(15),
		min         = 8,
		max         = 40,
	},
	.Font_Weight = {
		section     = .Appearance,
		key         = "editor_font_weight",
		name        = "Font weight",
		description = "100 is thin, 400 regular, 700 bold.",
		keywords    = "font thickness bold light thin heavy",
		default     = int(500),
		min         = 100,
		max         = 900,
		step        = 100,
	},
	.Line_Height = {
		section     = .Appearance,
		key         = "editor_line_height",
		name        = "Line height",
		description = "As a multiple of the font size.",
		keywords    = "font spacing leading",
		default     = f64(1.35),
		min         = 1,
		max         = 2.5,
		step        = 0.05,
	},
	.Letter_Spacing = {
		section     = .Appearance,
		key         = "editor_letter_spacing",
		name        = "Letter spacing",
		description = "Extra space between characters, in pixels.",
		keywords    = "font spacing tracking width",
		default     = f64(0),
		min         = -2,
		max         = 5,
		step        = 0.25,
	},
	.Animated_Caret = {
		section     = .Appearance,
		heading     = "Caret",
		key         = "animated_caret",
		name        = "Animated caret",
		description = "Slide the caret to its new place instead of jumping.",
		keywords    = "cursor smooth animation trail motion neovide",
		default     = false,
	},
	.Caret_Trail = {
		section     = .Appearance,
		key         = "caret_trail",
		name        = "Caret trail",
		description = "How much the caret stretches as it moves. 0% is a plain slide.",
		keywords    = "cursor smooth animation trail motion neovide strength",
		default     = f64(0.3),
		min         = 0,
		max         = 1,
		step        = 0.05,
		slider      = true,
	},
	.Auto_Close = {
		section     = .Editing,
		key         = "auto_close",
		name        = "Close brackets and quotes",
		description = "Typing an opening bracket or quote adds the closing one.",
		keywords    = "auto pair bracket parenthesis brace quote surround wrap",
		default     = true,
	},
	.Insert_Spaces = {
		section     = .Editing,
		key         = "insert_spaces",
		name        = "Indent with spaces",
		description = "Use spaces, not tabs, when a file's own indentation isn't detected.",
		keywords    = "tab tabs spaces indentation soft tabs",
		default     = false,
	},
	.Indent_Size = {
		section     = .Editing,
		key         = "indent_size",
		name        = "Spaces per indent",
		description = "How many spaces each indent adds.",
		keywords    = "tab size width indentation spaces",
		default     = int(4),
		min         = 1,
		max         = 8,
	},
	.Detect_Indentation = {
		section     = .Editing,
		key         = "detect_indentation",
		name        = "Detect indentation",
		description = "Follow the tabs or spaces a file already uses.",
		keywords    = "tab tabs spaces indentation auto guess",
		default     = true,
	},
	.Trim_Whitespace = {
		section     = .Editing,
		key         = "trim_trailing_whitespace",
		name        = "Trim trailing whitespace",
		description = "Remove spaces at the ends of lines when saving. Skips Markdown.",
		keywords    = "trailing whitespace spaces save clean",
		default     = false,
	},
	.Final_Newline = {
		section     = .Editing,
		key         = "insert_final_newline",
		name        = "End files with a line break",
		description = "Add a line break at the end when saving.",
		keywords    = "final newline eol end of file save",
		default     = false,
	},
	.Rulers = {
		section     = .Editing,
		key         = "rulers",
		name        = "Rulers",
		description = "Vertical guide lines at these columns, e.g. \"80, 100\".",
		keywords    = "ruler column guide margin line length wrap",
		default     = "",
	},
	.Highlight_Words = {
		section     = .Editing,
		key         = "highlight_occurrences",
		name        = "Highlight occurrences",
		description = "Mark the other places the selected text appears.",
		keywords    = "highlight occurrences word symbol selection match",
		default     = true,
	},
	.Highlight_Brackets = {
		section     = .Editing,
		key         = "highlight_brackets",
		name        = "Highlight matching brackets",
		description = "Mark the bracket at the caret and its match.",
		keywords    = "bracket match pair parenthesis brace highlight",
		default     = true,
	},
	.Terminal_Shell = {
		section     = .Terminal,
		key         = "shell",
		name        = "Shell",
		description = "Program new terminals run, e.g. \"pwsh -NoLogo\". Empty uses the default.",
		keywords    = "pwsh powershell cmd bash command line",
		default     = "",
	},
	.Terminal_Backend = {
		section     = .Terminal,
		key         = "backend",
		name        = "Keep terminals running",
		description = "Herdr keeps new terminals running after typo closes. Local ends them.",
		keywords    = "herdr persistent background session detach",
		default     = "local",
		choices     = []string{"local", "herdr"},
	},
	.Terminal_Smooth = {
		section     = .Scrolling,
		heading     = "Terminals",
		key         = "terminal_smooth",
		name        = "Smooth terminal scrolling",
		description = "Animate scrolling in terminals.",
		keywords    = "scroll animation wheel touchpad trackpad history scrollback",
		default     = true,
	},
	.Terminal_Lines = {
		section     = .Scrolling,
		key         = "terminal_lines",
		name        = "Terminal lines per notch",
		description = "How far one notch of the mouse wheel scrolls a terminal.",
		keywords    = "scroll speed wheel mouse history scrollback",
		default     = int(WHEEL_LINES),
		min         = 1,
		max         = 20,
	},
	.Terminal_Touchpad = {
		section     = .Scrolling,
		key         = "terminal_touchpad_speed",
		name        = "Terminal touchpad speed",
		description = "1 is the system's speed.",
		keywords    = "scroll speed touchpad trackpad precision history scrollback",
		default     = f64(1),
		min         = 0.25,
		max         = 4,
		step        = 0.25,
	},
	.Bundled_Conpty = {
		section     = .Terminal,
		key         = "bundled_conpty",
		name        = "Bundled console host" when ODIN_OS == .Windows else "",
		description = "Run new terminals in a faster console, from Windows Terminal.",
		keywords    = "conpty openconsole windows terminal",
		default     = true,
	},
	.Renderer = {
		section     = .Advanced,
		key         = "renderer",
		description = "Graphics backend. \"auto\" picks one. Applies on restart.",
		default     = "auto",
		choices     = []string{"auto", "direct3d11", "direct3d12", "vulkan", "gpu", "opengl"},
	},
	.Show_Fps = {
		section     = .Advanced,
		key         = "show_fps",
		name        = "Show FPS",
		description = "Show the frame rate in the status bar. Uses more power.",
		keywords    = "frame rate performance",
		default     = false,
	},
	.Markdown_View = {
		section     = .Markdown,
		key         = "view",
		name        = "Open Markdown as",
		description = "Rendered shows the formatting and can still be edited.",
		keywords    = "markdown preview rendered source live",
		default     = "rendered",
		choices     = []string{"rendered", "text"},
	},
	.Markdown_Font = {
		section     = .Markdown,
		key         = "font",
		name        = "Markdown font",
		description = "For rendered Markdown. Code uses the monospace font.",
		keywords    = "markdown font family typeface prose",
		default     = gfx.BUNDLED_MD_FAMILY,
		picker      = true,
	},
	.Markdown_Font_Size = {
		section     = .Markdown,
		key         = "font_size",
		name        = "Markdown font size",
		description = "Headings are larger.",
		keywords    = "markdown font text zoom",
		default     = int(16),
		min         = 10,
		max         = 32,
	},
	.Markdown_Line_Height = {
		section     = .Markdown,
		key         = "line_height",
		name        = "Markdown line height",
		description = "As a multiple of the font size.",
		keywords    = "markdown spacing leading",
		default     = f64(1.7),
		min         = 1.2,
		max         = 2.5,
		step        = 0.05,
	},
	.Markdown_Max_Width = {
		section     = .Markdown,
		key         = "max_width",
		name        = "Markdown text width",
		description = "In pixels. 0 fills the pane.",
		keywords    = "markdown readable line length width column wrap",
		default     = int(760),
		min         = 0,
		max         = 4000,
		step        = 20,
	},
	.Words = {
		section     = .Completions,
		key         = "words",
		name        = "Word completions",
		description = "Suggest words from the file. Fallback is only when the language " +
		              "server has none.",
		keywords    = "completion words buffer autocomplete suggestions",
		default     = "fallback",
		choices     = []string{"fallback", "enabled", "disabled"},
	},
	.Words_Min_Length = {
		section     = .Completions,
		key         = "words_min_length",
		name        = "Word completions after",
		description = "How many characters to type before words are suggested.",
		keywords    = "completion words minimum length characters",
		default     = int(3),
		min         = 1,
		max         = 10,
	},
	.Words_In_Text_Files = {
		section     = .Completions,
		key         = "words_in_text_files",
		name        = "Words in prose",
		description = "Suggest words in Markdown and plain text files too.",
		keywords    = "completion words markdown text prose",
		default     = false,
	},
	.Lsp_Fetch_Timeout = {
		section     = .Completions,
		key         = "lsp_fetch_timeout_ms",
		name        = "Wait for the language server",
		description = "Milliseconds before words are suggested without it. 0 always waits.",
		keywords    = "completion timeout language server lsp words",
		default     = int(500),
		min         = 0,
		max         = 5000,
		step        = 50,
	},
	.Lsp_Enabled = {
		section     = .Language_Servers,
		key         = "enabled",
		name        = "Language servers",
		description = "Adds hover info, go to definition, errors and completions.",
		keywords    = "lsp language server intellisense diagnostics completion",
		default     = true,
	},
	.Lsp_Hover_Delay = {
		section     = .Language_Servers,
		key         = "hover_delay",
		name        = "Hover delay",
		description = "Milliseconds before info shows over code. 0 turns it off.",
		keywords    = "lsp hover tooltip documentation popup",
		default     = int(400),
		min         = 0,
		max         = 3000,
		step        = 50,
	},
	.Agent_Look = {
		section     = .Permissions,
		heading     = "Agent pane",
		key         = "agent_look",
		name        = "Look at the window",
		description = "List panes, read typo's log and take screenshots, which show other " +
		              "terminals too.",
		keywords    = "agent typo ctl control permission screenshot see",
		default     = "allow",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Agent_Open = {
		section     = .Permissions,
		key         = "agent_open",
		name        = "Open and arrange",
		description = "Open files and diffs, move and name panes, write the commit message.",
		keywords    = "agent typo ctl control permission move focus diff git",
		default     = "allow",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Agent_Close = {
		section     = .Permissions,
		key         = "agent_close",
		name        = "Close panes",
		description = "typo still asks about unsaved changes and running programs.",
		keywords    = "agent typo ctl control permission",
		default     = "ask",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Agent_Run = {
		section     = .Permissions,
		key         = "agent_run",
		name        = "Run and type",
		description = "Start terminals, type, click and run commands: full control. " +
		              "Denying it doesn't limit the agent's own tools.",
		keywords    = "agent typo ctl control permission terminal command shell keys click",
		default     = "deny",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Agent_Restart = {
		section     = .Permissions,
		key         = "agent_restart",
		name        = "Restart typo",
		description = "Restart typo, or start another program in its place.",
		keywords    = "agent typo ctl control permission",
		default     = "deny",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Terminal_Look = {
		section     = .Permissions,
		heading     = "Programs in terminals",
		key         = "terminal_look",
		name        = "Look at the window",
		description = "List panes, read typo's log and take screenshots. Terminals an " +
		              "agent opened use the agent's permissions.",
		keywords    = "terminal typo ctl control permission screenshot see",
		default     = "allow",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Terminal_Open = {
		section     = .Permissions,
		key         = "terminal_open",
		name        = "Open and arrange",
		description = "Open files (typo <file> too) and diffs, move and name panes.",
		keywords    = "terminal typo ctl control permission move focus diff git",
		default     = "allow",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Terminal_Close = {
		section     = .Permissions,
		key         = "terminal_close",
		name        = "Close panes",
		description = "typo still asks about unsaved changes and running programs.",
		keywords    = "terminal typo ctl control permission",
		default     = "allow",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Terminal_Run = {
		section     = .Permissions,
		key         = "terminal_run",
		name        = "Run and type",
		description = "Start terminals, type, click and run commands: full control.",
		keywords    = "terminal typo ctl control permission command shell keys click",
		default     = "allow",
		choices     = []string{"allow", "ask", "deny"},
	},
	.Terminal_Restart = {
		section     = .Permissions,
		key         = "terminal_restart",
		name        = "Restart typo",
		description = "Restart typo, or start another program in its place.",
		keywords    = "terminal typo ctl control permission",
		default     = "allow",
		choices     = []string{"allow", "ask", "deny"},
	},
}


// What a project's settings file may do with a setting
Project_Policy :: enum {
	Any,      // set it
	Only_Off, // turn it off where the user has it on, never on
	Never,    // the user's only
}


// Each setting's policy. A project's settings come with its repository, which
// the user may only be looking at: they decide how the project's files look
// and are edited, never what runs, what outlives the window, what typo asks
// before it does, or what the whole window is. The switch names every setting,
// so a new one doesn't compile until it is placed here
project_policy :: proc(x: Setting) -> Project_Policy {
	switch x {
	// What runs: the shell and its console, and herdr-core, whose terminals
	// go on after typo
	case .Terminal_Shell, .Terminal_Backend, .Bundled_Conpty:
		return .Never

	// Language servers run the project's own code (build scripts, macros). A
	// project may do without them
	case .Lsp_Enabled:
		return .Only_Off

	// Text the user hasn't saved, kept outside the project: one whose files are
	// secret may keep it off the disk
	case .Keep_Unsaved:
		return .Only_Off

	// What agents and programs in terminals may do
	case .Agent_Look, .Agent_Open, .Agent_Close, .Agent_Run, .Agent_Restart,
	     .Terminal_Look, .Terminal_Open, .Terminal_Close, .Terminal_Run, .Terminal_Restart:
		return .Never

	// What typo asks first: without it, a session naming a huge file would
	// read it into memory as the project opens
	case .Ask_Above_Mb:
		return .Never

	// Read before a project is, or the whole window's (the frame rate keeps
	// frames coming)
	case .Restore_Session, .Renderer, .Show_Fps:
		return .Never

	case .Recent_Files, .Theme, .Ui_Font, .Sidebar_Side, .Font_Family, .Font_Size, .Font_Weight,
	     .Line_Height, .Letter_Spacing, .Animated_Caret, .Caret_Trail, .Text_Contrast,
	     .Text_Antialiasing:
		return .Any

	case .Auto_Close, .Insert_Spaces, .Indent_Size, .Detect_Indentation, .Trim_Whitespace,
	     .Final_Newline, .Highlight_Words, .Highlight_Brackets:
		return .Any

	// Free text, but only read as columns (ruler_columns)
	case .Rulers:
		return .Any

	case .Smooth_Scroll, .Scroll_Lines, .Touchpad_Speed, .Terminal_Smooth, .Terminal_Lines,
	     .Terminal_Touchpad:
		return .Any

	case .Markdown_View, .Markdown_Font, .Markdown_Font_Size, .Markdown_Line_Height,
	     .Markdown_Max_Width:
		return .Any

	case .Words, .Words_Min_Length, .Words_In_Text_Files, .Lsp_Fetch_Timeout, .Lsp_Hover_Delay:
		return .Any
	}
	return .Never
}


// The theme setting's choices, the themes' keys, which gfx lists at startup
@(init, private = "file")
init_theme_choices :: proc "contextless" () {
	SETTINGS[.Theme].choices = gfx.THEME_NAMES[:]
}

Setting_Value :: union {
	^bool,
	^int,
	^f64,
	^string,
}


setting_value :: proc(s: ^Setting_Values, x: Setting) -> Setting_Value {
	switch x {
	case .Restore_Session:      return &s.restore_session
	case .Keep_Unsaved:         return &s.keep_unsaved
	case .Recent_Files:         return &s.recent_files
	case .Ask_Above_Mb:         return &s.ask_above_mb
	case .Theme:                return &s.theme
	case .Ui_Font:              return &s.ui_font
	case .Sidebar_Side:         return &s.sidebar_side
	case .Font_Family:          return &s.font_family
	case .Font_Size:            return &s.font_size
	case .Font_Weight:          return &s.font_weight
	case .Line_Height:          return &s.line_height
	case .Letter_Spacing:       return &s.letter_spacing
	case .Animated_Caret:       return &s.animated_caret
	case .Caret_Trail:          return &s.caret_trail
	case .Auto_Close:           return &s.auto_close
	case .Insert_Spaces:        return &s.insert_spaces
	case .Indent_Size:          return &s.indent_size
	case .Detect_Indentation:   return &s.detect_indentation
	case .Trim_Whitespace:      return &s.trim_whitespace
	case .Final_Newline:        return &s.final_newline
	case .Rulers:               return &s.rulers
	case .Highlight_Words:      return &s.highlight_words
	case .Highlight_Brackets:   return &s.highlight_brackets
	case .Smooth_Scroll:        return &s.smooth_scroll
	case .Scroll_Lines:         return &s.scroll_lines
	case .Touchpad_Speed:       return &s.touchpad_speed
	case .Text_Contrast:        return &s.text_contrast
	case .Text_Antialiasing:    return &s.text_antialiasing
	case .Terminal_Shell:       return &s.terminal_shell
	case .Terminal_Backend:     return &s.terminal_backend
	case .Terminal_Smooth:      return &s.terminal_smooth
	case .Terminal_Lines:       return &s.terminal_lines
	case .Terminal_Touchpad:    return &s.terminal_touchpad
	case .Bundled_Conpty:       return &s.bundled_conpty
	case .Renderer:             return &s.renderer
	case .Show_Fps:             return &s.show_fps
	case .Markdown_View:        return &s.markdown_view
	case .Markdown_Font:        return &s.markdown_font
	case .Markdown_Font_Size:   return &s.markdown_font_size
	case .Markdown_Line_Height: return &s.markdown_line_height
	case .Markdown_Max_Width:   return &s.markdown_max_width
	case .Words:                return &s.words
	case .Words_Min_Length:     return &s.words_min_length
	case .Words_In_Text_Files:  return &s.words_in_text_files
	case .Lsp_Fetch_Timeout:    return &s.lsp_fetch_timeout
	case .Lsp_Enabled:          return &s.lsp_enabled
	case .Lsp_Hover_Delay:      return &s.lsp_hover_delay
	case .Agent_Look:           return &s.permissions[.Agent][.Look]
	case .Agent_Open:           return &s.permissions[.Agent][.Open]
	case .Agent_Close:          return &s.permissions[.Agent][.Close]
	case .Agent_Run:            return &s.permissions[.Agent][.Run]
	case .Agent_Restart:        return &s.permissions[.Agent][.Restart]
	case .Terminal_Look:        return &s.permissions[.Terminal][.Look]
	case .Terminal_Open:        return &s.permissions[.Terminal][.Open]
	case .Terminal_Close:       return &s.permissions[.Terminal][.Close]
	case .Terminal_Run:         return &s.permissions[.Terminal][.Run]
	case .Terminal_Restart:     return &s.permissions[.Terminal][.Restart]
	}
	return nil
}


// "appearance.theme"
setting_path :: proc(x: Setting) -> string {
	section := SECTION_KEYS[SETTINGS[x].section]
	return strings.concatenate({section, ".", SETTINGS[x].key}, context.temp_allocator)
}


// Replaces an owned string with a copy (the app's name for owned.set)
set_string :: owned.set


setting_reset :: proc(s: ^Setting_Values, x: Setting) {
	switch v in setting_value(s, x) {
	case ^bool:   v^ = SETTINGS[x].default.(bool)
	case ^int:    v^ = SETTINGS[x].default.(int)
	case ^f64:    v^ = SETTINGS[x].default.(f64)
	case ^string: set_string(v, SETTINGS[x].default.(string))
	}
}


// Copies one setting's value from `src` to `dst`
setting_copy :: proc(dst, src: ^Setting_Values, x: Setting) {
	switch v in setting_value(dst, x) {
	case ^bool:   v^ = setting_value(src, x).(^bool)^
	case ^int:    v^ = setting_value(src, x).(^int)^
	case ^f64:    v^ = setting_value(src, x).(^f64)^
	case ^string: set_string(v, setting_value(src, x).(^string)^)
	}
}


// Whether two sets of values hold the same value for a setting
setting_same :: proc(a, b: ^Setting_Values, x: Setting) -> bool {
	switch v in setting_value(a, x) {
	case ^bool:   return v^ == setting_value(b, x).(^bool)^
	case ^int:    return v^ == setting_value(b, x).(^int)^
	case ^f64:    return v^ == setting_value(b, x).(^f64)^
	case ^string: return v^ == setting_value(b, x).(^string)^
	}
	return false
}


setting_values_destroy :: proc(s: ^Setting_Values) {
	for x in Setting {
		v, is_string := setting_value(s, x).(^string)
		if is_string do delete(v^)
	}
	s^ = {}
}


// Puts the user's settings back to their defaults: every value, the
// keybindings and the servers' tables
settings_reset_all :: proc(s: ^Settings) {
	for x in Setting do setting_reset(&s.user, x)
	for cmd in Command do s.bindings[cmd] = default_bindings(cmd)
	s.terminal_commands = DEFAULT_TERMINAL_COMMANDS
	langs.server_overrides_clear(&s.servers)
	plugin_settings_destroy(&s.plugins)
	settings_resolve(s)
}


// Drops every value the project sets: the user's apply again
settings_clear_project :: proc(s: ^Settings) {
	setting_values_destroy(&s.project.values)
	s.project.set = {}
	settings_resolve(s)
}


// Works out the values in effect: the project's where it sets one, else the
// user's
settings_resolve :: proc(s: ^Settings) {
	for x in Setting {
		// Turned on again for the project: it follows the user's
		on, is_bool := setting_value(&s.project.values, x).(^bool)
		if is_bool && on^ && project_policy(x) == .Only_Off {
			s.project.set -= {x}
		}

		from := x in s.project.set ? &s.project.values : &s.user
		setting_copy(&s.values, from, x)
	}

	// The shell's program, looked up on a thread before a terminal starts it
	if s == &g.settings do term.shell_prefetch(s.terminal_shell)
}


// Steps a choice, bool or number setting by `dir` (-1 or +1), clamped
setting_step :: proc(s: ^Setting_Values, x: Setting, dir: int) {
	info := SETTINGS[x]
	step := info.step != 0 ? info.step : 1

	switch v in setting_value(s, x) {
	case ^bool:
		v^ = dir > 0

	case ^int:
		v^ = clamp(v^ + dir * int(step), int(info.min), int(info.max))

	case ^f64:
		v^ = clamp(math.round(v^ / step + f64(dir)) * step, info.min, info.max)

	case ^string:
		if len(info.choices) == 0 do return

		i := 0
		for c, j in info.choices {
			if c == v^ do i = j
		}
		last := len(info.choices) - 1
		set_string(v, info.choices[clamp(i + dir, 0, last)])
	}
}


// --- Load / save -------------------------------------------------------------------

// Called once at startup, before the window shows: works out the path, then
// reads the file at once, and has the config thread watch it. Without one,
// nothing is written until a setting changes
settings_init :: proc(s: ^Settings) {
	settings_reset_all(s)

	// Where the file is
	if override := os.get_env("TYPO_SETTINGS", context.temp_allocator); override != "" {
		s.path = strings.clone(override)
	} else if pref := sdl.GetPrefPath("", "typo"); pref != nil {
		s.path = strings.concatenate({string(cstring(pref)), "settings.toml"})
		sdl.free(pref)
	} else {
		s.error = strings.clone("no settings directory available; using defaults")
		return
	}

	unread := settings_load(s)

	// Watched from its time as read; one that couldn't be read is read again
	mtime, _ := os.last_write_time_by_name(s.path)
	if unread do mtime = CONFIG_READ_AGAIN
	config_watch(.User_Settings, s.path, mtime)
}


// Saves are written down beside settings.toml while they are under way
// (savefile/journal.odin)
saves_journal_init :: proc() {
	if g.settings.path == "" do return

	folder, _ := os.join_path({os.dir(g.settings.path), "saves"}, context.temp_allocator)
	savefile.journal_set(folder)
}


settings_destroy :: proc(s: ^Settings) {
	setting_values_destroy(&s.values)
	setting_values_destroy(&s.user)
	setting_values_destroy(&s.project.values)
	for &o in s.servers do langs.server_override_destroy(&o)
	delete(s.servers)
	plugin_settings_destroy(&s.plugins)
	delete(s.path)
	delete(s.error)
	delete(s.project_error)
	for &f in s.files do settings_file_destroy(&f)
	s^ = {}
}


// Reads settings.toml at once (at startup, and in tests). On a syntax error
// the current settings are kept, and changes aren't written until it is
// fixed; invalid values fall back to their defaults. Either way the problem
// is shown in the settings window. `unread` when it couldn't be read at all
settings_load :: proc(s: ^Settings) -> (unread: bool) {
	loaded := settings_read_file(s.path, .User)
	unread = loaded.unread
	settings_take_user(s, &loaded)
	return
}


// What a settings file says, owned: read on the config thread, or at once
Loaded_Settings :: struct {
	read:              bool, // read and parsed; else `problems` says why, and nothing is set
	missing:           bool, // there is no such file (not read)
	unread:            bool, // it couldn't be read (another program held it): read again
	values:            Setting_Values,
	set:               bit_set[Setting], // the values it sets: all, for the user's
	bindings:          Bindings,                       // the user's
	terminal_commands: bit_set[Command],               // the user's
	servers:           [dynamic]langs.Server_Override, // the user's
	plugins:           Plugin_Settings,                // the user's
	pinned:            [dynamic]string,                // a project's, as written
	problems:          string,
}


// Reads and parses a settings file of either layer (on any thread). The
// user's gives every value, the defaults where it leaves one out or has an
// invalid one; a project's only what it sets
settings_read_file :: proc(path: string, scope: Settings_Scope) -> (l: Loaded_Settings) {
	data, err := read_file_shared(path, context.temp_allocator)
	switch err {
	case .None:
		return settings_parse(string(data), scope)
	case .Missing:
		l.missing = true
	case .Busy, .Failed:
		l.unread = true
		l.problems = fmt.aprintf("could not read %s", path)
	}
	return
}


// Parses a settings file's text (see settings_read_file)
settings_parse :: proc(text: string, scope: Settings_Scope) -> (l: Loaded_Settings) {
	name := scope == .User ? "settings.toml" : ".typo/settings.toml"
	doc, err := toml.parse(text, context.temp_allocator)
	defer toml.destroy(doc, context.temp_allocator)
	if err.line != 0 {
		l.problems = fmt.aprintf("%s line %d: %s", name, err.line, err.msg)
		return
	}

	l.read = true
	problems := make([dynamic]string, context.temp_allocator)

	// The settings: the user's from their defaults
	if scope == .User {
		for x in Setting do setting_reset(&l.values, x)
		l.set = ~bit_set[Setting]{}
	}
	for x in Setting {
		// Where it is, or where it was before it moved
		path := setting_path(x)
		v, found := toml.get(doc.root, path)
		if !found && MOVED_SETTINGS[x] != "" {
			path = MOVED_SETTINGS[x]
			v, found = toml.get(doc.root, path)
		}
		if !found do continue

		policy := scope == .Project ? project_policy(x) : .Any
		on, _ := v.(bool)
		switch {
		case policy == .Never:
			problem := fmt.tprintf("%s is set in your own settings.toml", path)
			append(&problems, problem)
		case policy == .Only_Off && on:
			why := "%s can only be turned off here; it is turned on in your own settings.toml"
			append(&problems, fmt.tprintf(why, path))
		case !set_from_toml(&l.values, x, v):
			append(&problems, setting_problem(&l.values, x, v, path))

			// A permission that can't be read isn't given
			if SETTINGS[x].section == .Permissions {
				set_string(setting_value(&l.values, x).(^string), ACCESS_NAMES[.Deny])
			}
		case:
			l.set += {x}
		}
	}

	switch scope {
	case .User:
		parse_bindings(&l.bindings, doc, &problems)
		parse_terminal_commands(&l.terminal_commands, doc, &problems)
		langs.load_server_overrides(&l.servers, doc, &problems)
		plugin_settings_parse(&l.plugins, doc, &problems)

	case .Project:
		if _, found := toml.get(doc.root, "keybindings"); found {
			append(&problems, "keybindings are set in your own settings.toml")
		}
		if _, found := toml.get(doc.root, TERMINAL_COMMANDS_KEY); found {
			append(&problems, TERMINAL_COMMANDS_KEY + " is set in your own settings.toml")
		}
		if _, found := toml.get(doc.root, PLUGINS_SECTION); found {
			append(&problems, "plugins are set in your own settings.toml")
		}
		parse_pinned(&l.pinned, doc, &problems)
	}
	section_problems(doc, scope, &problems)

	l.problems = strings.join(problems[:], "; ")
	return
}


// A section typo reads that is a value there: nothing in it is read, and
// typo can't write into it
@(private = "file")
section_problems :: proc(doc: ^toml.Document, scope: Settings_Scope, problems: ^[dynamic]string) {
	sections := make([dynamic]string, context.temp_allocator)
	for key in SECTION_KEYS do append(&sections, key)
	if scope == .Project do append(&sections, PINNED_SECTION)

	for key in sections {
		v, found := doc.root[key]
		_, is_table := v.(^toml.Table)
		if found && !is_table {
			append(problems, fmt.tprintf("%s must be a table, [%s]", key, key))
		}
	}
}


loaded_settings_destroy :: proc(l: ^Loaded_Settings) {
	setting_values_destroy(&l.values)
	for &o in l.servers do langs.server_override_destroy(&o)
	delete(l.servers)
	plugin_settings_destroy(&l.plugins)
	for path in l.pinned do delete(path)
	delete(l.pinned)
	delete(l.problems)
	l^ = {}
}


// The keybindings: one chord, or a list of them, from the defaults
@(private = "file")
parse_bindings :: proc(b: ^Bindings, doc: ^toml.Document, problems: ^[dynamic]string) {
	for cmd in Command do b[cmd] = default_bindings(cmd)

	for info, cmd in COMMANDS {
		path := strings.concatenate({"keybindings.", info.key}, context.temp_allocator)
		v, found := toml.get(doc.root, path)
		if !found do continue

		texts := make([dynamic]string, context.temp_allocator)
		#partial switch x in v {
		case string:
			append(&texts, x)
		case []toml.Value:
			for item in x {
				str, is_str := item.(string)
				if is_str do append(&texts, str)
			}
		}

		// Each chord once: a layout can give two names one key ("Ctrl+=", "Ctrl++")
		b[cmd] = {}
		n := 0
		for text in texts {
			chord, ok := parse_chord(text)
			switch {
			case !ok:
				append(problems, fmt.tprintf("keybindings.%s: unknown key %q", info.key, text))
			case n < MAX_CHORDS && !slice.contains(b[cmd][:n], chord):
				b[cmd][n] = chord
				n += 1
			}
		}
	}
}


// Where settings.toml lists the commands that work while a terminal has focus
TERMINAL_COMMANDS_SECTION :: "terminal"
TERMINAL_COMMANDS_NAME    :: "commands"
TERMINAL_COMMANDS_KEY     :: TERMINAL_COMMANDS_SECTION + "." + TERMINAL_COMMANDS_NAME


// The commands that work while a terminal has focus: terminal.commands, a list
// of command names, else the defaults
@(private = "file")
parse_terminal_commands :: proc(
	set: ^bit_set[Command],
	doc: ^toml.Document,
	problems: ^[dynamic]string,
) {
	set^ = DEFAULT_TERMINAL_COMMANDS
	v, found := toml.get(doc.root, TERMINAL_COMMANDS_KEY)
	if !found do return

	list, is_list := v.([]toml.Value)
	if !is_list {
		append(problems, TERMINAL_COMMANDS_KEY + " must be a list of command names")
		return
	}

	set^ = {}
	for item in list {
		name, _ := item.(string)
		cmd, known := command_from_key(name)
		switch {
		case !known:
			append(problems, fmt.tprintf("%s: unknown command %q", TERMINAL_COMMANDS_KEY, name))
		case cmd in EDITOR_COMMANDS:
			problem := fmt.tprintf("%s: %s only acts in editors", TERMINAL_COMMANDS_KEY, name)
			append(problems, problem)
		case:
			set^ += {cmd}
		}
	}
}


// A project's pinned files: project.pinned, a list of paths
@(private = "file")
parse_pinned :: proc(pinned: ^[dynamic]string, doc: ^toml.Document, problems: ^[dynamic]string) {
	v, found := toml.get(doc.root, PINNED_KEY)
	if !found do return

	list, is_list := v.([]toml.Value)
	if !is_list {
		append(problems, PINNED_KEY + " must be a list of paths")
		return
	}
	for item in list {
		path, is_string := item.(string)
		if is_string && path != "" {
			append(pinned, strings.clone(path))
		}
	}
}


// Where a project's settings file keeps its pinned files
PINNED_SECTION :: "project"
PINNED_NAME    :: "pinned"
PINNED_KEY     :: PINNED_SECTION + "." + PINNED_NAME


// Puts what settings.toml says in place of the user's settings (taking it).
// Without the file they are the defaults, as it sets nothing. On a problem
// reading it they stay as they were, and changes are written or not as
// settings_file.odin says
settings_take_user :: proc(s: ^Settings, l: ^Loaded_Settings) {
	defer loaded_settings_destroy(l)

	f := &s.files[.User]
	switch {
	case l.missing:
		settings_reset_all(s)
		settings_file_taken(s, .User)
		set_string(&s.error, "")
		return
	case l.unread:
		set_string(&s.error, settings_file_unread(f, l.problems))
		return
	case !l.read:
		f.unreadable = true
		set_string(&s.error, not_saved(l.problems))
		return
	}

	set_string(&s.error, l.problems)
	setting_values_destroy(&s.user)
	s.user, l.values = l.values, {}
	s.bindings = l.bindings
	s.terminal_commands = l.terminal_commands
	for &o in s.servers do langs.server_override_destroy(&o)
	delete(s.servers)
	s.servers, l.servers = l.servers, {}
	plugin_settings_destroy(&s.plugins)
	s.plugins, l.plugins = l.plugins, {}
	settings_resolve(s)
	settings_file_taken(s, .User)
}


// Puts what a project's settings file says in place of the project's layer
// (taking it; its pinned files are the project's to take first, and what the
// file says is noted once they are, project_settings_taken). A missing file
// sets nothing; on a problem reading it, the layer stays as it was, and
// changes are written or not as settings_file.odin says
settings_take_project :: proc(s: ^Settings, l: ^Loaded_Settings) {
	defer loaded_settings_destroy(l)

	f := &s.files[.Project]
	if l.unread {
		set_string(&s.project_error, settings_file_unread(f, l.problems))
		return
	}
	if !l.read && !l.missing {
		f.unreadable = true
		set_string(&s.project_error, not_saved(l.problems))
		return
	}

	f.unreadable = false
	set_string(&s.project_error, l.problems)
	setting_values_destroy(&s.project.values)
	s.project.values, l.values = l.values, {}
	s.project.set = l.set
	settings_resolve(s)
}


@(private = "file")
set_from_toml :: proc(s: ^Setting_Values, x: Setting, v: toml.Value) -> bool {
	info := SETTINGS[x]

	switch dst in setting_value(s, x) {
	case ^bool:
		b := v.(bool) or_return
		dst^ = b

	case ^int:
		n := v.(i64) or_return
		if f64(n) < info.min || f64(n) > info.max {
			return false
		}
		dst^ = int(n)

	case ^f64:
		n: f64
		#partial switch x in v {
		case f64: n = x
		case i64: n = f64(x)
		case:     return false
		}
		// Written so nan, which compares false with everything, is refused
		in_range := n >= info.min && n <= info.max
		if !in_range do return false

		dst^ = n

	case ^string:
		str := strings.trim_space(v.(string) or_return)
		if info.choices != nil && !contains(info.choices, str) {
			return false
		}
		if x == .Terminal_Shell && relative_shell(str) {
			return false
		}
		set_string(dst, str)
	}
	return true
}


// Whether a shell's command line names its program by a path that isn't
// absolute, which would be read from typo's current folder (the system folder)
@(private)
relative_shell :: proc(shell: string) -> bool {
	return lsp.program_is_relative(lsp.command_program(shell))
}


// Why a shell isn't taken
SHELL_PATH_PROBLEM :: "terminal.shell must name its program on PATH or by an absolute path"


// What is wrong with a setting's value `v`, read at `path`
@(private = "file")
setting_problem :: proc(s: ^Setting_Values, x: Setting, v: toml.Value, path: string) -> string {
	info := SETTINGS[x]

	switch _ in setting_value(s, x) {
	case ^bool:
		return fmt.tprintf("%s must be true or false", path)

	case ^int:
		lo, hi := int(info.min), int(info.max)
		return fmt.tprintf("%s must be a whole number from %d to %d", path, lo, hi)

	case ^f64:
		lo, hi := format_decimal(info.min), format_decimal(info.max)
		return fmt.tprintf("%s must be a number from %s to %s", path, lo, hi)

	case ^string:
		if info.choices != nil {
			choices := strings.join(info.choices, ", ", context.temp_allocator)
			return fmt.tprintf("%s must be one of: %s", path, choices)
		}
		if _, is_string := v.(string); is_string && x == .Terminal_Shell {
			return SHELL_PATH_PROBLEM
		}
	}
	return fmt.tprintf("%s must be a string", path)
}


// A number with up to two decimals and at least one: "1.35", "2.0", "-0.25"
format_decimal :: proc(v: f64) -> string {
	s := strings.trim_right(fmt.tprintf("%.2f", v), "0")
	if strings.has_suffix(s, ".") do s = fmt.tprintf("%s0", s)
	return s == "-0.0" ? "0.0" : s
}


@(private = "file")
contains :: proc(list: []string, s: string) -> bool {
	for x in list {
		if x == s do return true
	}
	return false
}


// Writes the file as a save does (savefile.save; on any thread). Returns its
// new time
write_file_atomic :: proc(path, text: string) -> (mtime: time.Time, ok: bool) {
	_ = os.make_directory_all(os.dir(path))

	parts := [1][]u8{transmute([]u8)text}
	if problem := savefile.save(path, parts[:]); problem != "" {
		message := fmt.tprintf("could not write %s: %s", path, problem)
		sdl.Log("%s", strings.clone_to_cstring(message, context.temp_allocator))
		return {}, false
	}

	mtime, _ = os.last_write_time_by_name(path)
	return mtime, true
}


// The user's settings changed (a value, the keybindings or the servers'
// tables): they are worked out again, what changed is written to settings.toml
// (on the config thread) and they are pushed into the running editor
settings_changed :: proc() {
	settings_resolve(&g.settings)
	settings_save(&g.settings)
	apply_settings()
}


// The project's layer changed: it is saved with the project's pinned files
// and pushed into the running editor
project_settings_changed :: proc() {
	settings_resolve(&g.settings)
	project_save_settings()
	apply_settings()
}


// A settings file changed on disk was read again (config_io.odin): its values
// replace its layer's, and apply
settings_file_read :: proc(file: Watched_File, l: ^Loaded_Settings) {
	readable := l.read || l.missing
	switch file {
	case .User_Settings:
		settings_take_user(&g.settings, l)
	case .Project_Settings:
		if readable {
			project_pins_read(l.pinned[:])
			g.project.has_file = !l.missing
		}
		settings_take_project(&g.settings, l)
		if readable do project_settings_taken()
	}

	// A file that couldn't be read or doesn't parse changed nothing
	if readable do apply_settings()
}


apply_settings :: proc() {
	// The theme, with glyphs drawn for its text (each theme the theme list
	// previews too, so it shows as it will be)
	gfx.theme = gfx.theme_by_name(g.settings.theme)
	gfx.text_set_contrast(&gfx.text_system, gfx.theme.text, f32(g.settings.text_contrast))

	// A new antialiasing reopens every font: Clay measures again next frame
	before := gfx.text_system.generation
	gfx.text_set_antialiasing(&gfx.text_system, antialiasing_setting())
	if gfx.text_system.generation != before do g.measure_stale = true

	for p in g.panes.open {
		t, is_terminal := p.content.(^Terminal)
		if is_terminal do terminal_apply_theme(t)
	}

	apply_editing_settings()
	apply_ui_font()
	apply_editor_font()
	apply_markdown_font()
	langs.settings_changed()
	plugins_settings_changed()
}


// The editing settings in effect: pairs, and the indentation of open files
// that don't show their own
apply_editing_settings :: proc() {
	textedit.options.auto_close = g.settings.auto_close
	for d in all_documents() {
		if d.status != .Text do continue
		for e in d.views do editor_apply_indent(e)
	}
}


@(private = "file")
antialiasing_setting :: proc() -> gfx.Antialiasing {
	switch g.settings.text_antialiasing {
	case "subpixel":  return .Subpixel
	case "grayscale": return .Grayscale
	}
	return .Auto
}


// Points the interface (everything Clay lays out as text) at the configured
// family, like apply_editor_font. Clay keeps what it measured with the old
// faces; that is reset at the start of the next frame, outside any layout
apply_ui_font :: proc() {
	if !gfx.text_system.ready do return

	ts := &gfx.text_system
	regular, semibold, bold, italic, bold_italic, found := gfx.ui_family_sources(
		&g.fonts,
		g.settings.ui_font,
	)
	if !found do gfx.fonts_scan(&g.fonts)

	before := ts.generation
	gfx.text_set_source(ts, .Body, regular)
	gfx.text_set_source(ts, .SemiBold, semibold)
	gfx.text_set_source(ts, .Bold, bold)
	gfx.text_set_source(ts, .Italic, italic)
	gfx.text_set_source(ts, .Bold_Italic, bold_italic)
	if ts.generation != before do g.measure_stale = true
}


// Points rendered Markdown at the configured family, like apply_editor_font
apply_markdown_font :: proc() {
	if !gfx.text_system.ready do return

	sources, found := gfx.markdown_family_sources(&g.fonts, g.settings.markdown_font)
	if !found do gfx.fonts_scan(&g.fonts)

	for src, face in sources {
		gfx.text_set_source(&gfx.text_system, gfx.MD_FONTS[face], src)
	}
}


// Points the editor and terminal at the configured family. One that isn't
// bundled needs the installed fonts scanned; this runs again once that is done
// (see app_iterate)
apply_editor_font :: proc() {
	if !gfx.text_system.ready do return

	regular, bold, italic, found := gfx.font_family_sources(
		&g.fonts,
		g.settings.font_family,
		g.settings.font_weight,
	)
	if !found do gfx.fonts_scan(&g.fonts)

	gfx.text_set_source(&gfx.text_system, .Editor, regular)
	gfx.text_set_source(&gfx.text_system, .Editor_Bold, bold)
	gfx.text_set_source(&gfx.text_system, .Editor_Italic, italic)
}
