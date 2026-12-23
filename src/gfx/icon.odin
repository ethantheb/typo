package gfx

import clay "../../vendor/clay-odin"

Icon :: enum u8 {
	Chevron_Left,
	Chevron_Right,
	Chevron_Down,
	Sidebar,
	Settings,
	Close,
	Restart,
	Terminal,
	Maximize,
	Restore,
	Eye,
	Code,
	Check,
	Image_Off,
	Move_Horizontal,
	Fold_Horizontal,
	File_Text,
	File_Code,
	Plus,
	Minus,
	Pencil,
	Trash,
	Alert,
	Folder_Plus,
	File_Plus,
	Folder_Open,
	Arrow_Up,
	Arrow_Down,
	Case_Sensitive,
	Whole_Word,
	Regex,
	Scissors,
	Copy,
	Clipboard,
	Select_All,
	Go_To,
	Search,
	Pin,
	Pin_Off,
	Git_Branch,
	Git_Compare,
	Undo,
	Refresh,
	Arrow_Right,
	Cloud_Upload,
	Cloud_Download,
	Chevron_Up,
	Folder,
	App_Window,
	Columns,
	Rows,
	Palette,
	Mouse,
	Text_Cursor,
	Puzzle,
	Shield,
	Keyboard,
	Sliders,
	Menu,
	Save,
	History,
	Log_Out,
	Ban,
	Bot,
	Brain,
	Circle,
	Circle_Dot,
	Circle_Stop,
	Circle_X,
	Globe,
	Info,
	List_Checks,
	Message,
	Pause,
	Question,
	Square,
	Wrench,
	// Files by kind (file_icons.odin in the app picks them)
	File,
	File_Braces,
	File_Sliders,
	File_Lock,
	File_Key,
	File_Image,
	File_Archive,
	File_Terminal,
	File_Sheet,
	File_Music,
	File_Video,
	File_Type,
	File_Digit,
	File_Diff,
	File_Box,
	File_Badge,
	File_Clock,
	File_Question,
}

// Codepoints in assets/fonts/lucide.ttf (see lucide-static's font/codepoints.json)
ICON_GLYPHS := [Icon]string {
	.Chevron_Left    = "",
	.Chevron_Right   = "",
	.Chevron_Down    = "",
	.Sidebar         = "", // panel-left
	.Settings        = "",
	.Close           = "", // x
	.Restart         = "", // rotate-ccw
	.Terminal        = "", // square-terminal
	.Maximize        = "", // maximize-2
	.Restore         = "", // minimize-2
	.Eye             = "",
	.Code            = "",
	.Check           = "",
	.Image_Off       = "",
	.Move_Horizontal = "", // move-horizontal
	.Fold_Horizontal = "", // fold-horizontal
	.File_Text       = "", // file-text
	.File_Code       = "", // file-code
	.Plus            = "",
	.Minus           = "",
	.Pencil          = "",
	.Trash           = "", // trash-2
	.Alert           = "", // triangle-alert
	.Folder_Plus     = "", // folder-plus
	.File_Plus       = "", // file-plus
	.Folder_Open     = "", // folder-open
	.Arrow_Up        = "\ue04a", // arrow-up
	.Arrow_Down      = "\ue042", // arrow-down
	.Case_Sensitive  = "\ue3d9", // case-sensitive
	.Whole_Word      = "\ue3df", // whole-word
	.Regex           = "\ue1fc", // regex
	.Scissors        = "\ue14e", // scissors
	.Copy            = "\ue09e", // copy
	.Clipboard       = "\ue3e8", // clipboard-paste
	.Select_All      = "\ue1cb", // box-select
	.Go_To           = "\ue0a2", // corner-down-right
	.Search          = "\ue151", // search
	.Pin             = "\ue259", // pin
	.Pin_Off         = "\ue2b6", // pin-off
	.Git_Branch     = "\ue0e2", // git-branch
	.Git_Compare     = "\ue359", // git-compare
	.Undo            = "\ue2a1", // undo-2
	.Refresh         = "\ue145", // refresh-cw
	.Arrow_Right     = "\ue049", // arrow-right
	.Cloud_Upload    = "\ue091", // cloud-upload
	.Cloud_Download  = "\ue089", // cloud-download
	.Chevron_Up      = "\ue070", // chevron-up
	.Folder          = "\ue0d7", // folder
	.App_Window      = "\ue426", // app-window
	.Columns         = "\ue098", // columns-2
	.Rows            = "\ue439", // rows-2
	.Palette         = "\ue1dd", // palette
	.Mouse           = "\ue28e", // mouse
	.Text_Cursor     = "\ue265", // text-cursor-input
	.Puzzle          = "\ue29c", // puzzle
	.Shield          = "\ue158", // shield
	.Keyboard        = "\ue284", // keyboard
	.Sliders         = "\ue29a", // sliders-horizontal
	.Menu            = "\ue115", // menu
	.Save            = "\ue14d", // save
	.History         = "\ue1f5", // history
	.Log_Out         = "\ue10e", // log-out
	.Ban             = "\ue051", // ban
	.Bot             = "\ue1bb", // bot
	.Brain           = "\ue3c6", // brain
	.Circle          = "\ue076", // circle
	.Circle_Dot      = "\ue345", // circle-dot
	.Circle_Stop     = "\ue083", // circle-stop
	.Circle_X        = "\ue084", // circle-x
	.Globe           = "\ue0e8", // globe
	.Info            = "\ue0f9", // info
	.List_Checks     = "\ue1d0", // list-checks
	.Message         = "\ue117", // message-square
	.Pause           = "\ue12e", // pause
	.Question        = "\ue568", // message-circle-question-mark
	.Square          = "\ue167", // square
	.Wrench          = "\ue1b1", // wrench
	.File            = "\ue0c0", // file
	.File_Braces     = "\ue36c", // file-braces-corner (apart from file-code at 16 px)
	.File_Sliders    = "\ue5a0", // file-sliders
	.File_Lock       = "\ue31e", // file-lock-2
	.File_Key        = "\ue31d", // file-key-2
	.File_Image      = "\ue31c", // file-image
	.File_Archive    = "\ue30d", // file-archive
	.File_Terminal   = "\ue328", // file-terminal
	.File_Sheet      = "\ue326", // file-spreadsheet
	.File_Music      = "\ue55e", // file-music
	.File_Video      = "\ue32b", // file-video-2
	.File_Type       = "\ue329", // file-type
	.File_Digit      = "\ue0c4", // file-digit
	.File_Diff       = "\ue317", // file-diff
	.File_Box        = "\ue310", // file-box
	.File_Badge      = "\ue30f", // file-badge-2
	.File_Clock      = "\ue315", // file-clock
	.File_Question   = "\ue322", // file-question-mark
}

// The color lives here rather than in backgroundColor, which Clay would draw
// as a filled rectangle
Icon_Data :: struct {
	kind:  Icon,
	color: clay.Color,
	size:  u16,
	badge: Maybe(Icon_Badge), // a small icon over its top right corner
}

// A small icon on another's top right corner (a pinned terminal's pin). The
// icon under it stops a gap short of it, so it reads on any background
Icon_Badge :: struct {
	kind:  Icon,
	color: clay.Color,
}

// A badge's size, as a share of its icon's
BADGE_SCALE :: 0.62
