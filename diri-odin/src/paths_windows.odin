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

// The person's PATH as it is now, in the temp allocator. Diri's own is from when it was opened, so a
// program installed since is only in this one.
win_user_path :: proc() -> string {
	size: win32.DWORD
	if win32.RegGetValueW(win32.HKEY_CURRENT_USER, win32.L("Environment"), win32.L("Path"), win32.RRF_RT_REG_SZ, nil, nil, &size) != 0 do return ""
	buf := make([]u16, size / 2 + 1, context.temp_allocator)
	if win32.RegGetValueW(win32.HKEY_CURRENT_USER, win32.L("Environment"), win32.L("Path"), win32.RRF_RT_REG_SZ, nil, raw_data(buf), &size) != 0 do return ""
	path, _ := win32.wstring_to_utf8(cstring16(raw_data(buf)), -1, context.temp_allocator)
	return path
}
