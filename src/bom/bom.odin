package bom

// The UTF-8 byte order mark some programs start a file with. It isn't text: a
// file is read without it (strip), offsets into its text start after it, and
// whatever writes the file puts it back where it was (length)


MARK := [3]u8{0xEF, 0xBB, 0xBF}


// The bytes of the mark `data` starts with: 3, or 0 without one
length :: proc(data: []u8) -> int {
	if len(data) < len(MARK) do return 0
	return string(data[:len(MARK)]) == string(MARK[:]) ? len(MARK) : 0
}


// Takes the mark off the start of `data`, moving the text down to where it
// began, so the slice returned is freed as `data` was. Whether it had one
strip :: proc(data: []u8) -> (text: []u8, marked: bool) {
	n := length(data)
	if n == 0 do return data, false

	copy(data, data[n:])
	return data[:len(data) - n], true
}


// What a file whose text is `marked` starts with, for writing it
prefix :: proc(marked: bool) -> []u8 {
	return marked ? MARK[:] : nil
}
