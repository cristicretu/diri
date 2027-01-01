package diri

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

Changes_Selection :: struct {
	file, old: Changes_Version,
	digest, index_digest: [32]u8,
	writable: bool,
}

changes_versions :: proc(r: ^Changes_Root, f: ^Changes_File) -> (v: Changes_Selection, ok: bool) {
	v.file, ok = changes_file_version(r.id.top, f.rel)
	if !ok || (v.file.id == {}) != (f.status == 'D') do return {}, false
	if f.old != "" {
		v.old, ok = changes_file_version(r.id.top, f.old)
		if !ok || v.old.id != {} do return {}, false
	}
	return v, true
}

changes_preview :: proc(s: ^Changes_Snapshot, selected: int, version: ^Changes_Selection) -> (^Diff_Result, Changes_Error) {
	f := &s.files[selected]
	r := &s.roots[f.root]
	if f.problem != .None do return nil, f.problem
	picture := diff_picture_path(f.rel)
	if f.binary && !picture do return nil, .Binary
	g := Changes_Git{cwd = r.id.top, deadline = dterm_now_ms()+4000}
	if !changes_prepare(&g, r.id) || !changes_unchanged(&g, r) do return nil, .Changed
	checked := [1]Changes_File{f^}
	if !changes_check_attrs(&g, checked[:]) || checked[0].problem != .None do return nil, .Untrusted
	v, valid := changes_versions(r, f)
	if !valid do return nil, .Untrusted
	// Parent projects display project-relative names but read from one verified
	// child. Leave pictures read-only, as for all other binary previews.
	if picture {
		if !changes_unchanged(&g, r) do return nil, .Changed
		h := runtime.heap_allocator()
		out := new(Diff_Result, h)
		out.cwd = strings.clone(r.id.top, h)
		out.scope = .Uncommitted
		out.label = strings.clone("Uncommitted", h)
		p := &out.patch
		p.allocator = h
		p.files = make([dynamic]Diff_File, h)
		p.ctx_texts = make([dynamic]string, h)
		df := Diff_File{binary = true, ctx_first = -1}
		df.new_path = strings.clone(f.project, h)
		df.old_path = strings.clone(f.old != "" ? f.previous : f.project, h)
		append(&p.ctx_texts, df.old_path, df.new_path)
		switch f.status {
		case '?', 'A': df.status = .Added
		case 'D': df.status = .Deleted
		case 'R': df.status = .Renamed
		}
		append(&p.files, df)
		diff_picture_range(p, r.id.top, r.base, "")
		p.pictures.prefix = len(r.prefix) + 1
		p.pictures.version = v.file
		out.bytes = diff_result_bytes(out)
		version^ = v
		return out, .None
	}
	body, patch := "", ""
	if v.file.id != {} {
		if v.file.size > DIFF_FILE_MAX_BYTES do return nil, .Large
		var_ok: bool
		body, var_ok = changes_read(fmt.tprintf("%s/%s", g.cwd, f.rel), v.file, DIFF_FILE_MAX_BYTES)
		if !var_ok do return nil, .Changed
		if diff_looks_binary(transmute([]u8)body) || !utf8.valid_string(body) do return nil, .Binary
		if strings.count(body, "\n") > 50000 do return nil, .Large
	}
	if f.status == '?' {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "diff --git a/%s b/%s\nnew file mode 100644\n", f.rel, f.rel)
		diff_append_added_text(&b, f.rel, body)
		patch = strings.to_string(b)
	} else {
		patch = changes_diff(&g, r.base, "--patch", f)
	}
	if g.err != .None do return nil, g.err
	if patch == "" || !changes_unchanged(&g, r) do return nil, .Changed
	if after, ok := changes_versions(r, f); !ok || after != v do return nil, .Changed
	if strings.count(patch, "\n") > 50000 || len(patch) > 4<<20 do return nil, .Large
	if !utf8.valid_string(patch) do return nil, .Binary
	h := runtime.heap_allocator()
	p := diff_parse_patch(patch, h)
	if len(p.files) != 1 || p.truncated || (f.status != '?' && (diff_file_display_path(&p.files[0]) != f.rel ||
	   f.old != "" && p.files[0].old_path != f.old)) {
		diff_patch_destroy(&p)
		return nil, .Invalid
	}
	// The rendered patch uses project paths throughout, including anchors,
	// comments and quotes. Keep those strings with the owned context texts.
	df := &p.files[0]
	if df.binary { diff_patch_destroy(&p); return nil, .Binary }
	df.new_path = f.project
	df.old_path = f.old != "" ? f.previous : f.project
	diff_enrich(&p, {body})
	df.old_path = strings.clone(df.old_path, h)
	df.new_path = strings.clone(df.new_path, h)
	append(&p.ctx_texts, df.old_path, df.new_path)
	out := new(Diff_Result, h)
	out.cwd = strings.clone(r.id.top, h)
	out.patch = p
	out.scope = .Uncommitted
	out.label = strings.clone("Uncommitted", h)
	out.bytes = diff_result_bytes(out)
	v.digest = changes_digest(body)
	v.index_digest, v.writable = changes_index_digest(r)
	version^ = v
	return out, .None
}
