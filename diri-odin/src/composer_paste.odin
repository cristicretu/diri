package diri

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// Text on the clipboard that does not fit in the message box goes in as an attached .txt file, so
// nothing a person pastes is cut off.

PASTE_MAX :: 16 << 20

// True when the clipboard's text was too long for what is left of the box and is now attached.
composer_paste_as_file :: proc(app: ^App_State) -> bool {
	room := FIELD_CAP - app.composer_field.len + len(field_selected_text(&app.composer_field))
	n := int(diri_os_clipboard_text_len())
	if n < room || n > PASTE_MAX do return false
	buf := make([]u8, n + 1)
	defer delete(buf)
	got := int(diri_os_clipboard_get(raw_data(buf), i32(len(buf))))
	if got <= 0 do return false
	path := paste_write_file(diri_data_dir(context.temp_allocator), buf[:got])
	return len(path) > 0 && composer_add_attachment(app, path)
}

@(private = "file")
paste_write_file :: proc(data_dir: string, text: []u8) -> string {
	dir := fmt.tprintf("%s/pasted-text", data_dir)
	if !os.exists(dir) && os.make_directory(dir, {.Read_User, .Write_User, .Execute_User}) != nil do return ""
	path := fmt.tprintf("%s/pasted-%d.txt", dir, time.to_unix_nanoseconds(time.now()) / 1_000_000)
	if os.write_entire_file(path, text, {.Read_User, .Write_User}) != nil do return ""
	return path
}

@(test)
test_paste_too_long_is_kept_whole_in_a_file :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "diri-paste-*", context.temp_allocator)
	if derr != nil do return
	defer os.remove_all(dir)
	text := make([]u8, FIELD_CAP * 2, context.temp_allocator)
	for &b, i in text do b = u8('a' + i % 26)
	path := paste_write_file(dir, text)
	testing.expect(t, len(path) > 0, "written")
	back, err := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, err == nil && string(back) == string(text), "every byte is there")
}

@(test)
test_field_takes_a_long_paste :: proc(t: ^testing.T) {
	f := new(Text_Field)
	defer free(f)
	text := make([]u8, 40_000, context.temp_allocator)
	for &b, i in text do b = u8('a' + i % 26)
	testing.expect(t, field_append_text(f, string(text), true), "pasted")
	testing.expect_value(t, f.len, 40_000)
	testing.expect(t, field_str(f) == string(text), "nothing cut")
}
