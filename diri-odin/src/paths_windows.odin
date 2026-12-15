package diri

import "core:fmt"
import win32 "core:sys/windows"

// Whether `dir` holds a file called `name` with any extension. One question to the disk: looking for
// an agent asks this of every folder on PATH, and for most of them the answer is no.
win_dir_has_named :: proc(dir, name: string) -> bool {
	found: win32.WIN32_FIND_DATAW
	h := win32.FindFirstFileW(win32.utf8_to_wstring(fmt.tprintf("%s/%s.*", dir, name)), &found)
	if h == win32.INVALID_HANDLE_VALUE do return false
	win32.FindClose(h)
	return true
}
