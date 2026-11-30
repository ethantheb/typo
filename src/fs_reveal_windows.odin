#+build windows
package editor

import "base:runtime"
import "core:strings"
import win "core:sys/windows"

foreign import shell32 "system:Shell32.lib"

@(default_calling_convention = "system", private = "file")
foreign shell32 {
	ILCreateFromPathW :: proc(path: win.LPCWSTR) -> rawptr ---
	ILFree :: proc(pidl: rawptr) ---
	SHOpenFolderAndSelectItems :: proc(
		folder: rawptr,
		count: win.UINT,
		items: rawptr,
		flags: win.DWORD,
	) -> win.HRESULT ---
}


// Explorer: a folder opens, a file is selected in its folder (as Explorer's own
// "Open file location" does). On the reveal's thread
reveal_in_file_manager :: proc(path: string, is_dir: bool) {
	// The shell's calls want COM on the thread
	co := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	defer if win.SUCCEEDED(co) do win.CoUninitialize()

	heap := runtime.heap_allocator()
	native, _ := strings.replace_all(path, "/", "\\", heap)
	defer delete(native, heap)
	wide := win.utf8_to_wstring(native, heap)
	defer free(rawptr(wide), heap)

	if is_dir {
		_ = win.ShellExecuteW(nil, win.L("open"), wide, nil, nil, win.SW_SHOWNORMAL)
		return
	}

	item := ILCreateFromPathW(wide)
	if item == nil do return
	defer ILFree(item)
	_ = SHOpenFolderAndSelectItems(item, 0, nil, 0)
}
