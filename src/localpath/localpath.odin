package localpath

import "core:path/filepath"
import "core:strings"

// Paths written in content (a document's links, images and wikilinks, a
// plugin's arguments), checked before anything looks at them. Looking at a
// path on another machine connects there and signs in with the user's
// credentials (Windows sends their NTLM hash to any host a path names), and
// can take tens of seconds; a device's name (CON, COM1, \\.\pipe\x) isn't a
// file. So a path may lead only to this computer's files, or to the share the
// base itself is on: resolve reads the path as written, then, off the UI
// thread, links_stay_local follows the symbolic links and junctions on its way
// (links_windows.odin), which the system would follow to a share


// The full path `path` names (temp): relative to the folder `base`, or false
// when it isn't a local file's path. Refused on Windows: a network path
// (`\\host\share`, `//host/share`, mixed) on another share than base's, a
// device path (`\\.\`, `\\?\`, `\??\`), a device's name in any folder and with
// any extension (`NUL`, `com1.txt`), a path relative to a drive's own current
// folder (`C:x`), and characters no file name has (`?`, `*`, `"`, `<`, `>`,
// `|`, a colon past the drive's, control characters). A path from the root
// (`\x`) is on base's drive or share. Without an absolute base, only absolute
// paths are taken. Pure: it never asks the system
resolve :: proc(base, path: string) -> (full: string, ok: bool) {
	if path == "" do return

	when ODIN_OS == .Windows {
		return resolve_windows(base, path)
	} else {
		if strings.index_byte(path, 0) >= 0 do return

		if filepath.is_abs(path) do return clean(path)
		if !filepath.is_abs(base) do return
		return join(base, path)
	}
}


// Whether a path starts with two separators of either kind: a network path
// (`\\host\share`, `//host/share`) or a Windows device path (`\\.\`, `\\?\`)
is_network :: proc(path: string) -> bool {
	return len(path) >= 2 && is_separator(path[0]) && is_separator(path[1])
}


// Whether resolve needs a base for the path: a relative one, or on Windows
// one from the root of base's drive (`\x`)
needs_base :: proc(path: string) -> bool {
	if path == "" do return false

	when ODIN_OS == .Windows {
		if is_network(path) do return false
		if is_separator(path[0]) do return true
		return !(len(path) >= 2 && path[1] == ':')
	} else {
		return !filepath.is_abs(path)
	}
}


@(private = "file")
resolve_windows :: proc(base, path: string) -> (full: string, ok: bool) {
	if !plain_chars(path) || has_device_name(path) {
		return
	}

	switch {
	// Another machine's share, taken only when it is base's
	case is_network(path):
		share := unc_share(path)
		if share == "" || !strings.equal_fold(share, unc_share(base)) {
			return
		}
		return clean(path)

	// From the root of base's drive or share
	case is_separator(path[0]):
		volume := base_volume(base)
		if volume == "" do return
		return clean(strings.concatenate({volume, path}, context.temp_allocator))

	// A drive's path ("C:\x"; "C:x" has no separator and was refused)
	case has_drive(path):
		return clean(path)
	}

	// Relative to base
	if base_volume(base) == "" do return
	return join(base, path)
}


// Whether every character may be in a path to a file: none that no file name
// has, and a colon only after a drive's letter, followed by a separator.
// `?` rules out `\\?\` and `\??\`, which skip the system's checks of a path
@(private)
plain_chars :: proc(path: string) -> bool {
	for i in 0 ..< len(path) {
		switch path[i] {
		case 0 ..< 0x20, '<', '>', '"', '|', '?', '*':
			return false
		case ':':
			drives := i == 1 && has_drive(path)
			if !drives do return false
		}
	}
	return true
}


// Whether a path starts with a drive's letter, a colon and a separator
@(private)
has_drive :: proc(path: string) -> bool {
	if len(path) < 3 || path[1] != ':' || !is_separator(path[2]) {
		return false
	}

	c := path[0]
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}


// Whether some part of the path names a device, as Windows reads it: its name
// before any extension and trailing spaces, in any case ("nul", "Com1.png",
// "CON .txt"). Newer versions read a name with an extension as a file's, older
// ones as the device's; both are refused
@(private)
has_device_name :: proc(path: string) -> bool {
	rest := path
	for rest != "" {
		end := strings.index_any(rest, `/\`)
		part := end >= 0 ? rest[:end] : rest
		rest = end >= 0 ? rest[end + 1:] : ""

		if dot := strings.index_byte(part, '.'); dot >= 0 {
			part = part[:dot]
		}
		if is_device(strings.trim_right(part, " ")) do return true
	}
	return false
}


// Windows' reserved device names. COM and LPT take a digit, or ¹, ² or ³
@(private = "file")
DEVICES :: [?]string{"CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"}

@(private = "file")
NUMBERED_DEVICES :: [?]string{"COM", "LPT"}

@(private = "file")
SUPERSCRIPT_DIGITS :: [?]string{"¹", "²", "³"}


@(private = "file")
is_device :: proc(name: string) -> bool {
	for device in DEVICES {
		if strings.equal_fold(name, device) do return true
	}

	if len(name) < 4 do return false
	for prefix in NUMBERED_DEVICES {
		if !strings.equal_fold(name[:3], prefix) do continue

		number := name[3:]
		if len(number) == 1 && number[0] >= '0' && number[0] <= '9' {
			return true
		}
		for digit in SUPERSCRIPT_DIGITS {
			if number == digit do return true
		}
	}
	return false
}


// The `\\host\share` a network path is on, with backslashes; "" for any other
// path, a device path (`\\.\`, `\\?\`) or one without a host and a share
@(private)
unc_share :: proc(path: string) -> string {
	if !is_network(path) do return ""

	// The host, then the share, each ended by a separator or the path's end
	host_end := name_end(path, 2)
	if host_end == 2 || host_end >= len(path) {
		return ""
	}
	share_end := name_end(path, host_end + 1)
	if share_end == host_end + 1 do return ""

	// "\\.\" and "\\?\" are device paths
	host := path[2:host_end]
	if host == "." || host == "?" {
		return ""
	}

	share, _ := strings.replace_all(path[:share_end], "/", `\`, context.temp_allocator)
	return share
}


// Where the name starting at `from` ends: at a separator or the path's end
@(private)
name_end :: proc(path: string, from: int) -> int {
	at := from
	for at < len(path) && !is_separator(path[at]) {
		at += 1
	}
	return at
}


// The drive ("C:") or share (`\\host\share`) a full path is on; "" for others
@(private = "file")
base_volume :: proc(base: string) -> string {
	if is_network(base) do return unc_share(base)
	if has_drive(base) do return base[:2]
	return ""
}


@(private = "file")
clean :: proc(path: string) -> (full: string, ok: bool) {
	cleaned, err := filepath.clean(path, context.temp_allocator)
	return cleaned, err == nil
}


@(private = "file")
join :: proc(base, path: string) -> (full: string, ok: bool) {
	joined, err := filepath.join({base, path}, context.temp_allocator)
	return joined, err == nil
}


@(private)
is_separator :: proc(c: u8) -> bool {
	return c == '/' || c == '\\'
}
