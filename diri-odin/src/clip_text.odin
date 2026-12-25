package diri

// The clipboard, whole. A fixed buffer here would cut what was copied without a word.

// All of the text on the clipboard.
clip_text :: proc(allocator := context.temp_allocator) -> string {
	n := int(diri_os_clipboard_text_len())
	if n <= 0 do return ""
	buf := make([]u8, n + 1, allocator)
	return string(buf[:max(0, int(diri_os_clipboard_get(raw_data(buf), i32(len(buf)))))])
}

PATHS_MAX :: 256 * 1024 // bytes of file paths taken at once

// Paths of the files on the clipboard, one a line; a picture is saved in `save_dir` first.
clip_files :: proc(save_dir: cstring) -> string {
	clip_peek_seen() // clip_peek.odin: pasted, so no longer news
	buf := make([]u8, PATHS_MAX, context.temp_allocator)
	return string(buf[:max(0, int(diri_os_clipboard_extract_files(save_dir, raw_data(buf), i32(len(buf)))))])
}

// Paths of the files the person picks, one a line.
pick_files :: proc() -> string {
	buf := make([]u8, PATHS_MAX, context.temp_allocator)
	return string(buf[:max(0, int(diri_os_pick_files(raw_data(buf), i32(len(buf)))))])
}

// One line at the top of the window, for a few seconds.
app_notice :: proc(key: Str_Id) {
	g_keys.notice = tr(g_app.locale, key)
	g_keys.notice_t = 3
}
