#+build !windows
package testlist

// Not looked at outside Windows, where build.py runs a package in one process


@(private)
image_section :: proc(name: string) -> []u8 {
	return nil
}


@(private)
in_image :: proc(at: rawptr, size: int) -> bool {
	return false
}
