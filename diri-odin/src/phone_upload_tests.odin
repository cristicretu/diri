package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_phone_upload_name_is_only_a_name :: proc(t: ^testing.T) {
	is :: proc(t: ^testing.T, given, want: string, loc := #caller_location) {
		testing.expect_value(t, phone_upload_name(given), want, loc = loc)
	}
	is(t, "Q3 report.pdf", "Q3 report.pdf")
	is(t, "Žluťoučký kůň.txt", "Žluťoučký kůň.txt")
	is(t, "../../.ssh/authorized_keys", "authorized_keys")
	is(t, `C:\Users\me\notes.md`, "notes.md")
	is(t, ".bashrc", "bashrc")
	is(t, "-rf.sh", "rf.sh")
	is(t, "a\nb\x00c\u202etxt.exe", "abctxt.exe")
	is(t, "$(id)`x`:1?.csv", "-(id)-x--1-.csv")
	is(t, "con.txt", "file-con.txt")
	is(t, "COM1", "file-COM1")
	is(t, "trailing. . ", "trailing")
	for nothing in ([?]string{"", ".", "..", "a/", "\x01", "\xff\xfe"}) do is(t, nothing, "")

	long := phone_upload_name(fmt.tprintf("%s.pdf", strings.repeat("é", 200, context.temp_allocator)))
	testing.expect(t, len(long) <= PHONE_UPLOAD_NAME_MAX && strings.has_suffix(long, "é.pdf"), long)
}

@(test)
test_phone_uploaded_file_is_found_by_id_alone :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/diri-up-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	os.remove_all(dir)
	defer os.remove_all(dir)
	r: Phone_Request
	r.body = transmute([]u8)string("a,b\n")
	res: Phone_Response
	phone_upload_file(&r, &res, dir, "../sales.csv")
	testing.expect_value(t, res.status, 200)
	body := string(res.body[:])
	at := strings.index(body, `"id":"`) + 6
	if !testing.expect(t, at >= 6 && len(body) >= at + 32, body) do return
	id := body[at:][:32]
	path, ok := phone_uploaded_file(dir, id)
	testing.expect(t, ok && path == fmt.tprintf("%s/%s/sales.csv", dir, id), path)
	for bad in ([?]string{"", "..", strings.repeat("0", 32, context.temp_allocator), strings.repeat("../", 11, context.temp_allocator)[:32], strings.to_upper(id, context.temp_allocator)}) {
		if bad == id do continue // an id with no letters in it
		_, found := phone_uploaded_file(dir, bad)
		testing.expect(t, !found, bad)
	}
}
