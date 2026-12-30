package diri

import "core:crypto"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

// Files shared from the phone (feature `uploadFiles`). A picture is kept under its id alone, as
// `phone-uploads/<id>.jpg`. Any other file keeps its name, which tells the agent what it is, in a
// folder of its own: `phone-uploads/<id>/report.pdf`. The phone only ever hears the id, and a name
// is never taken back from it as a path.

PHONE_UPLOAD_NAME_MAX :: 120

// The last part of `name`, as a name every system can store and no shell or prompt reads as
// anything else. "" when nothing of it is left.
phone_upload_name :: proc(name: string, allocator := context.temp_allocator) -> string {
	if !utf8.valid_string(name) do return ""
	base := name
	if i := strings.last_index_any(base, `/\`); i >= 0 do base = base[i + 1:]
	sb := strings.builder_make(0, len(base), context.temp_allocator)
	for c in base {
		switch c {
		case 0 ..< 0x20, 0x7f ..< 0xa0, 0x2028, 0x2029, 0x200e, 0x200f, 0x202a ..= 0x202e, 0x2066 ..= 0x2069: // unseen, or turning the rest around
		case '<', '>', ':', '"', '|', '?', '*', '`', '$': strings.write_byte(&sb, '-')
		case: strings.write_rune(&sb, c)
		}
	}
	out := strings.trim_left(strings.trim_right(strings.to_string(sb), ". "), ".- ")
	if len(out) > PHONE_UPLOAD_NAME_MAX {
		ext := ""
		if i := strings.last_index_byte(out, '.'); i > 0 && len(out) - i <= 16 do ext = out[i:]
		out = fmt.tprintf("%s%s", strings.trim_right(phone_clip(out, PHONE_UPLOAD_NAME_MAX - len(ext)), ". "), ext)
	}
	stem := out
	if i := strings.index_byte(stem, '.'); i >= 0 do stem = stem[:i]
	stem = strings.to_lower(stem, context.temp_allocator)
	reserved := stem == "con" || stem == "prn" || stem == "aux" || stem == "nul" // Windows keeps these
	if len(stem) == 4 && (stem[:3] == "com" || stem[:3] == "lpt") && stem[3] >= '0' && stem[3] <= '9' do reserved = true
	return strings.clone(reserved ? fmt.tprintf("file-%s", out) : out, allocator)
}

phone_upload_file :: proc(r: ^Phone_Request, res: ^Phone_Response, dir, wanted: string) {
	name := phone_upload_name(wanted)
	if len(name) == 0 {
		phone_error(res, 400, "that file has no name")
		return
	}
	if len(r.body) == 0 {
		phone_error(res, 400, "that file is empty")
		return
	}
	b: [16]u8
	crypto.rand_bytes(b[:])
	id := fmt.tprintf("%016x%016x", (^u64)(&b[0])^, (^u64)(&b[8])^)
	own := fmt.tprintf("%s/%s", dir, id)
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(own, context.temp_allocator))
	if diri_atomic_write_file(strings.clone_to_cstring(fmt.tprintf("%s/%s", own, name), context.temp_allocator), raw_data(r.body), i32(len(r.body))) != 0 {
		_ = os.remove(own)
		phone_error(res, 500, "couldn't save the file")
		return
	}
	phone_ok(res, fmt.tprintf(`{{"id":"%s"}}`, id))
}

// The one file under an id from `phone_upload_file`.
phone_uploaded_file :: proc(dir, id: string) -> (string, bool) {
	if len(id) != 32 do return "", false
	for c in transmute([]u8)id do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return "", false
	ents, err := os.read_all_directory_by_path(fmt.tprintf("%s/%s", dir, id), context.temp_allocator)
	if err != nil do return "", false
	for e in ents do if e.type == .Regular && !strings.has_prefix(e.name, ".") do return fmt.tprintf("%s/%s/%s", dir, id, e.name), true
	return "", false
}
