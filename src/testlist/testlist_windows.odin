package testlist

import "core:debug/pe"
import "core:strings"
import win "core:sys/windows"

// The executable in memory: where it is, and its writable data


// The bytes of a section of the executable that holds globals, nil if it has
// none: ".data", or ".bss" for those that start as zeros, which MSVC's linker
// puts in .data and others (Odin's radlink) keep apart
@(private)
image_section :: proc(name: string) -> []u8 {
	base, headers := image()
	first := uintptr(&headers.OptionalHeader) + uintptr(headers.FileHeader.SizeOfOptionalHeader)
	sections := ([^]pe.Section_Header32)(first)

	for &section in sections[:headers.FileHeader.NumberOfSections] {
		if strings.trim_right_null(string(section.name[:])) == name {
			start := base + uintptr(section.virtual_address)
			return ([^]u8)(start)[:section.virtual_size]
		}
	}
	return nil
}


// Whether the `size` bytes at `at` are inside the executable
@(private)
in_image :: proc(at: rawptr, size: int) -> bool {
	base, headers := image()
	end := base + uintptr(headers.OptionalHeader.SizeOfImage)
	return uintptr(at) >= base && uintptr(at) < end && uintptr(size) <= end - uintptr(at)
}


@(private = "file")
image :: proc() -> (base: uintptr, headers: ^win.IMAGE_NT_HEADERS64) {
	module := win.GetModuleHandleW(nil)
	base = uintptr(module)
	dos := (^win.IMAGE_DOS_HEADER)(base)
	return base, (^win.IMAGE_NT_HEADERS64)(base + uintptr(dos.e_lfanew))
}
