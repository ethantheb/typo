#+build windows
package localpath

import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

// The links on a path's way: a symbolic link or a junction in a folder can
// name another machine's share, and the system follows a symbolic link there
// (its local-to-remote evaluation is on by default) as it would the path
// itself. So before anything looks at a path content names, each name on its
// way below the base is checked, and a link's target is checked as a path
// resolve takes, then walked in turn


// How many links a path may pass through, under the system's own 63
@(private = "file")
LINK_DEPTH_MAX :: 31

// A reparse tag whose data names where the system goes on to (a symbolic
// link, a junction, and others the system's filters follow)
@(private = "file")
NAME_SURROGATE :: 0x2000_0000

// Where a link's paths start in its reparse data: after the tag, the length
// and the offsets and lengths of its two names; a symbolic link's after its
// flags too
@(private = "file")
SYMLINK_PATHS :: 20

@(private = "file")
MOUNT_POINT_PATHS :: 16


// What a reparse point is, as far as following a path goes
@(private)
Reparse_Kind :: enum u8 {
	Not_A_Link, // its data stays here (a cloud file's placeholder, deduplication)
	Link,       // a symbolic link or a junction, to `Reparse_Target`
	Unknown,    // another name surrogate, or data that can't be read: refused
}

// A link's target as the system stores it: an NT path (`\??\C:\x`,
// `\??\UNC\host\share\x`), or a symbolic link's path relative to its folder
@(private)
Reparse_Target :: struct {
	name:     string,
	relative: bool,
}


// Whether the links `full` passes through below where it parts from `base`
// (each folder on its way, then the file) all lead to this computer or to
// base's share, as resolve takes a path, and those links' targets in turn.
// `full` is one resolve gave. A link whose target can't be read is refused;
// a name that isn't there ends the walk, as nothing can be past it. Asks the
// file system (each name's attributes, a link's target): off the UI thread
links_stay_local :: proc(base, full: string) -> bool {
	return walk(base, full, 0)
}


@(private = "file")
walk :: proc(base, full: string, depth: int) -> bool {
	if depth > LINK_DEPTH_MAX do return false

	at := walk_start(base, full)
	for at < len(full) {
		end := name_end(full, at)
		part := full[:end]
		at = end + 1

		// A name's own attributes: a link isn't followed to ask
		attrs := win.GetFileAttributesW(wide(part))
		if attrs == win.INVALID_FILE_ATTRIBUTES {
			err := win.GetLastError()
			return err == win.ERROR_FILE_NOT_FOUND || err == win.ERROR_PATH_NOT_FOUND
		}
		if attrs & win.FILE_ATTRIBUTE_REPARSE_POINT == 0 do continue

		if !link_stays_local(base, part, depth) do return false
	}
	return true
}


// Whether a link leads to this computer or base's share, and the links on
// its target's way too
@(private = "file")
link_stays_local :: proc(base, link: string, depth: int) -> bool {
	data, read := read_reparse(link)
	if !read do return false

	target, kind := parse_reparse(data)
	switch kind {
	case .Not_A_Link:
		return true
	case .Unknown:
		return false
	case .Link:
	}

	to, ok := link_target(base, link, target)
	if !ok do return false
	return walk(base, to, depth + 1)
}


// Where the names of `full` to look at start: past its root (a drive's, a
// share's or a volume's) and the folders it has in common with base, which
// base reached on its own
@(private = "file")
walk_start :: proc(base, full: string) -> int {
	start := root_end(full)
	if start < 0 || start >= len(full) {
		return len(full)
	}
	if root_end(base) != start || !same_names(base[:start], full[:start]) {
		return start
	}

	// The folders in common, a name at a time
	at := start
	for at < len(full) && at < len(base) {
		full_end := name_end(full, at)
		base_end := name_end(base, at)
		if full_end != base_end || !same_names(full[at:full_end], base[at:base_end]) {
			break
		}
		start = min(full_end + 1, len(full))
		at = full_end + 1
	}
	return start
}


// Where a full path's first name after its root starts: past `C:\`,
// `\\host\share\` or `\\?\Volume{...}\`; -1 for another path
@(private = "file")
root_end :: proc(path: string) -> int {
	if has_drive(path) do return 3

	if share := unc_share(path); share != "" {
		return len(share) + 1
	}

	VOLUME :: `\\?\Volume{`
	if strings.has_prefix(path, VOLUME) {
		close := strings.index(path, `}\`)
		if close > 0 do return close + 2
	}
	return -1
}


// Whether two paths' names are the same, as Windows compares them (case
// aside), whichever separators they have
@(private = "file")
same_names :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false

	for i in 0 ..< len(a) {
		if is_separator(a[i]) && is_separator(b[i]) {
			continue
		}
		if lower(a[i]) != lower(b[i]) do return false
	}
	return true
}


@(private = "file")
lower :: proc(c: u8) -> u8 {
	return c >= 'A' && c <= 'Z' ? c + 32 : c
}


// Where a link leads (temp), as resolve takes it with base: a relative
// target from the link's folder; an absolute one an NT path to a drive, a
// share or a local volume. Any other is refused
@(private)
link_target :: proc(base, link: string, target: Reparse_Target) -> (full: string, ok: bool) {
	// From the link's folder; on a share only if it is base's
	if target.relative {
		full, ok = resolve(filepath.dir(link), target.name)
		if !ok do return

		share := unc_share(full)
		if share != "" && !strings.equal_fold(share, unc_share(base)) {
			return "", false
		}
		return full, true
	}

	NT :: `\??\`
	if !strings.has_prefix(target.name, NT) do return
	rest := target.name[len(NT):]

	// A share, a drive, or a volume by its name (a folder a drive is mounted on)
	UNC :: `UNC\`
	switch {
	case len(rest) > len(UNC) && strings.equal_fold(rest[:len(UNC)], UNC):
		return resolve(base, strings.concatenate({`\\`, rest[len(UNC):]}, context.temp_allocator))
	case has_drive(rest):
		return resolve(base, rest)
	case is_volume(rest):
		return strings.concatenate({`\\?\`, rest}, context.temp_allocator), true
	}
	return
}


// Whether an NT path's rest names a local volume and a path on it:
// `Volume{<GUID>}\...`, with nothing in it a file's name can't have
@(private = "file")
is_volume :: proc(path: string) -> bool {
	VOLUME :: "Volume{"
	GUID :: 36

	end := len(VOLUME) + GUID
	if len(path) < end + 2 || !strings.has_prefix(path, VOLUME) {
		return false
	}
	if path[end] != '}' || path[end + 1] != '\\' {
		return false
	}

	rest := path[end + 2:]
	return rest == "" || (plain_chars(rest) && !has_device_name(rest))
}


// A link's reparse data (temp), read without following it
@(private = "file")
read_reparse :: proc(path: string) -> (data: []u8, ok: bool) {
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE
	flags := win.FILE_FLAG_OPEN_REPARSE_POINT | win.FILE_FLAG_BACKUP_SEMANTICS
	h := win.CreateFileW(wide(path), 0, share, nil, win.OPEN_EXISTING, flags, nil)
	if h == win.INVALID_HANDLE_VALUE do return
	defer win.CloseHandle(h)

	buf := make([]u8, win.MAXIMUM_REPARSE_DATA_BUFFER_SIZE, context.temp_allocator)
	got: win.DWORD
	asked := win.DeviceIoControl(
		h,
		win.FSCTL_GET_REPARSE_POINT,
		nil,
		0,
		raw_data(buf),
		win.DWORD(len(buf)),
		&got,
		nil,
	)
	if !asked do return
	return buf[:got], true
}


// What reparse data says: a symbolic link's or a junction's target (its
// substitute name, the one the system follows), else whether it leads
// elsewhere at all. Data that doesn't hold together is Unknown
@(private)
parse_reparse :: proc(data: []u8) -> (target: Reparse_Target, kind: Reparse_Kind) {
	if len(data) < 8 do return {}, .Unknown

	// Its tag, and where its paths start
	tag := read_u32(data, 0)
	paths: int
	switch tag {
	case win.IO_REPARSE_TAG_SYMLINK:
		paths = SYMLINK_PATHS
		if len(data) < paths do return {}, .Unknown
		target.relative = read_u32(data, 16) & win.SYMLINK_FLAG_RELATIVE != 0
	case win.IO_REPARSE_TAG_MOUNT_POINT:
		paths = MOUNT_POINT_PATHS
		if len(data) < paths do return {}, .Unknown
	case:
		leads_on := tag & NAME_SURROGATE != 0
		return {}, leads_on ? .Unknown : .Not_A_Link
	}

	// The substitute name, in UTF-16
	lo := paths + int(read_u16(data, 8))
	hi := lo + int(read_u16(data, 10))
	if hi == lo || (hi - lo) % 2 != 0 || hi > len(data) {
		return {}, .Unknown
	}
	units := make([]u16, (hi - lo) / 2, context.temp_allocator)
	for &unit, i in units do unit = read_u16(data, lo + 2 * i)

	name, err := win.utf16_to_utf8(units, context.temp_allocator)
	if err != nil || name == "" {
		return {}, .Unknown
	}

	target.name = name
	return target, .Link
}


@(private = "file")
read_u16 :: proc(data: []u8, at: int) -> u16 {
	return u16(data[at]) | u16(data[at + 1]) << 8
}


@(private = "file")
read_u32 :: proc(data: []u8, at: int) -> u32 {
	return u32(read_u16(data, at)) | u32(read_u16(data, at + 2)) << 16
}


// A path as the system's calls take it (temp): a long one in its `\\?\` form
@(private = "file")
wide :: proc(path: string) -> win.wstring {
	native := path
	long := len(path) >= win.MAX_PATH - 12
	switch {
	case !long, strings.has_prefix(path, `\\?\`):
	case is_network(path):
		native = strings.concatenate({`\\?\UNC\`, path[2:]}, context.temp_allocator)
	case:
		native = strings.concatenate({`\\?\`, path}, context.temp_allocator)
	}
	return win.utf8_to_wstring(native, context.temp_allocator)
}


// Makes the empty folder `path` a junction to `target`, an NT path
// (`\??\C:\x`), whichever target it names: for tests, as making one needs no
// privilege where a symbolic link does
make_junction :: proc(path, target: string) -> bool {
	data := mount_point_data(target)

	access := win.GENERIC_WRITE
	share := win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE
	flags := win.FILE_FLAG_OPEN_REPARSE_POINT | win.FILE_FLAG_BACKUP_SEMANTICS
	h := win.CreateFileW(wide(path), access, share, nil, win.OPEN_EXISTING, flags, nil)
	if h == win.INVALID_HANDLE_VALUE do return false
	defer win.CloseHandle(h)

	got: win.DWORD
	set := win.DeviceIoControl(
		h,
		win.FSCTL_SET_REPARSE_POINT,
		raw_data(data),
		win.DWORD(len(data)),
		nil,
		0,
		&got,
		nil,
	)
	return bool(set)
}


// A junction's reparse data (temp): its target as both names
@(private)
mount_point_data :: proc(target: string) -> []u8 {
	return reparse_data(win.IO_REPARSE_TAG_MOUNT_POINT, target, false)
}


// A symbolic link's reparse data (temp), for tests
@(private)
symlink_data :: proc(target: string, relative: bool) -> []u8 {
	return reparse_data(win.IO_REPARSE_TAG_SYMLINK, target, relative)
}


@(private = "file")
reparse_data :: proc(tag: u32, target: string, relative: bool) -> []u8 {
	name := win.utf8_to_utf16(target, context.temp_allocator)
	name_bytes := len(name) * 2
	paths := tag == win.IO_REPARSE_TAG_SYMLINK ? SYMLINK_PATHS : MOUNT_POINT_PATHS

	// The header, then the name twice (substitute and print), each ended by a
	// null
	size := paths + 2 * (name_bytes + 2)
	data := make([]u8, size, context.temp_allocator)
	put_u32(data, 0, tag)
	put_u16(data, 4, u16(size - 8))
	put_u16(data, 8, 0)
	put_u16(data, 10, u16(name_bytes))
	put_u16(data, 12, u16(name_bytes + 2))
	put_u16(data, 14, u16(name_bytes))
	if tag == win.IO_REPARSE_TAG_SYMLINK {
		put_u32(data, 16, relative ? win.SYMLINK_FLAG_RELATIVE : 0)
	}
	for unit, i in name {
		put_u16(data, paths + 2 * i, unit)
		put_u16(data, paths + name_bytes + 2 + 2 * i, unit)
	}
	return data
}


@(private = "file")
put_u16 :: proc(data: []u8, at: int, value: u16) {
	data[at] = u8(value)
	data[at + 1] = u8(value >> 8)
}


@(private = "file")
put_u32 :: proc(data: []u8, at: int, value: u32) {
	put_u16(data, at, u16(value))
	put_u16(data, at + 2, u16(value >> 16))
}
