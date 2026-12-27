package diri

import "core:compress/deflate"
import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// Pure-Odin Office document (.docx, .xlsx, .pptx) text sidecar extractor.
//
// Extracts readable plain text from OOXML ZIP archives using Odin's `core:compress/deflate`
// (zero external binaries or dependencies) into a content-keyed `.txt` sidecar cached under
// `<data_dir>/extracted/`. `[Attached files]` annotates each Office attachment with
// `(text extracted to: <sidecar>)` so every agent (Claude, Codex, Gemini, ACP, Pi) can read
// Word, Excel and PowerPoint attachments cleanly without shelling out to python/unzip.

OFFICE_MAX_ARCHIVE_BYTES  :: 16 << 20 // 16 MiB max source file size
OFFICE_MAX_EXPANDED_BYTES :: 64 << 20 // 64 MiB max total uncompressed archive size (zip-bomb guard)
OFFICE_MAX_ENTRY_BYTES    :: 16 << 20 // 16 MiB max single XML entry uncompressed size
OFFICE_MAX_OUTPUT_BYTES   :: 1 << 20  // 1 MiB max extracted text output
OFFICE_MAX_ENTRIES        :: 4096

OFFICE_XLSX_MAX_ROWS  :: 10_000
OFFICE_XLSX_MAX_COLS  :: 512
OFFICE_XLSX_MAX_CELLS :: 200_000

attachment_is_office :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(low, ".docx") ||
		strings.has_suffix(low, ".xlsx") ||
		strings.has_suffix(low, ".pptx")
}

@(private = "file")
Office_Zip_Entry :: struct {
	name:         string,
	method:       u16,
	comp_size:    u32,
	uncomp_size:  u32,
	local_offset: u32,
	encrypted:    bool,
}

// Parses the ZIP central directory and enforces the total expanded-size zip-bomb limit.
@(private = "file")
office_zip_parse :: proc(data: []u8, allocator := context.temp_allocator) -> (entries: [dynamic]Office_Zip_Entry, ok: bool) {
	if len(data) < 22 do return nil, false
	// Locate End of Central Directory record (0x06054b50), scanning backwards up to 64 KiB + 22.
	min_eocd := max(0, len(data) - 65557)
	eocd := -1
	for i := len(data) - 22; i >= min_eocd; i -= 1 {
		if data[i] == 0x50 && data[i + 1] == 0x4b && data[i + 2] == 0x05 && data[i + 3] == 0x06 {
			comment_len, _ := endian.get_u16(data[i + 20:i + 22], .Little)
			if i + 22 + int(comment_len) == len(data) {
				eocd = i
				break
			}
		}
	}
	if eocd < 0 do return nil, false

	total_entries, _ := endian.get_u16(data[eocd + 10:eocd + 12], .Little)
	cd_size, _ := endian.get_u32(data[eocd + 12:eocd + 16], .Little)
	cd_off, _ := endian.get_u32(data[eocd + 16:eocd + 20], .Little)
	if total_entries == 0xffff || cd_size == 0xffffffff || cd_off == 0xffffffff do return nil, false
	if int(total_entries) > OFFICE_MAX_ENTRIES do return nil, false
	if u64(cd_off) + u64(cd_size) > u64(len(data)) do return nil, false

	entries = make([dynamic]Office_Zip_Entry, 0, int(total_entries), allocator)
	expanded_total: u64 = 0
	pos := int(cd_off)
	cd_end := pos + int(cd_size)
	for _ in 0 ..< int(total_entries) {
		if pos + 46 > cd_end do return nil, false
		sig, _ := endian.get_u32(data[pos:pos + 4], .Little)
		if sig != 0x02014b50 do return nil, false
		flags, _ := endian.get_u16(data[pos + 8:pos + 10], .Little)
		method, _ := endian.get_u16(data[pos + 10:pos + 12], .Little)
		comp_sz, _ := endian.get_u32(data[pos + 20:pos + 24], .Little)
		uncomp_sz, _ := endian.get_u32(data[pos + 24:pos + 28], .Little)
		name_len, _ := endian.get_u16(data[pos + 28:pos + 30], .Little)
		extra_len, _ := endian.get_u16(data[pos + 30:pos + 32], .Little)
		comment_len, _ := endian.get_u16(data[pos + 32:pos + 34], .Little)
		local_off, _ := endian.get_u32(data[pos + 42:pos + 46], .Little)

		hdr_end := pos + 46 + int(name_len) + int(extra_len) + int(comment_len)
		if hdr_end > cd_end do return nil, false
		if comp_sz == 0xffffffff || uncomp_sz == 0xffffffff || local_off == 0xffffffff do return nil, false

		expanded_total += u64(uncomp_sz)
		if expanded_total > OFFICE_MAX_EXPANDED_BYTES do return nil, false

		name := string(data[pos + 46:pos + 46 + int(name_len)])
		append(&entries, Office_Zip_Entry{
			name         = name,
			method       = method,
			comp_size    = comp_sz,
			uncomp_size  = uncomp_sz,
			local_offset = local_off,
			encrypted    = (flags & 1) != 0,
		})
		pos = hdr_end
	}
	return entries, true
}

@(private = "file")
office_zip_find :: proc(entries: []Office_Zip_Entry, name: string) -> (Office_Zip_Entry, bool) {
	for e in entries do if e.name == name do return e, true
	return {}, false
}

// Decompresses a single entry from `data` into `allocator` (caller deletes returned slice).
@(private = "file")
office_zip_read_entry :: proc(data: []u8, e: Office_Zip_Entry, allocator := context.allocator) -> ([]u8, bool) {
	if e.encrypted || e.uncomp_size > OFFICE_MAX_ENTRY_BYTES do return nil, false
	off := int(e.local_offset)
	if off + 30 > len(data) do return nil, false
	sig, _ := endian.get_u32(data[off:off + 4], .Little)
	if sig != 0x04034b50 do return nil, false
	name_len, _ := endian.get_u16(data[off + 26:off + 28], .Little)
	extra_len, _ := endian.get_u16(data[off + 28:off + 30], .Little)
	start := off + 30 + int(name_len) + int(extra_len)
	end := start + int(e.comp_size)
	if start > len(data) || end > len(data) || end < start do return nil, false
	payload := data[start:end]

	switch e.method {
	case 0: // Stored
		if e.comp_size != e.uncomp_size do return nil, false
		out := make([]u8, len(payload), allocator)
		copy(out, payload)
		return out, true
	case 8: // Deflate
		buf := make([dynamic]u8, 0, min(int(e.uncomp_size), OFFICE_MAX_ENTRY_BYTES), allocator)
		err := deflate.inflate_raw_from_bytes(&buf, payload, int(e.uncomp_size), OFFICE_MAX_ENTRY_BYTES, allocator)
		if err != nil {
			delete(buf)
			return nil, false
		}
		return buf[:], true
	}
	return nil, false
}

// ── Lightweight XML helpers ──────────────────────────────────────────────────

@(private = "file")
office_out_append :: proc(sb: ^strings.Builder, s: string, truncated: ^bool) {
	if truncated^ || len(s) == 0 do return
	rem := OFFICE_MAX_OUTPUT_BYTES - strings.builder_len(sb^)
	if rem <= 0 {
		truncated^ = true
		return
	}
	if len(s) <= rem {
		strings.write_string(sb, s)
		return
	}
	k := utf8_prefix_len(s, rem)
	if k > 0 do strings.write_string(sb, s[:k])
	truncated^ = true
}

@(private = "file")
office_out_byte :: proc(sb: ^strings.Builder, b: u8, truncated: ^bool) {
	if truncated^ do return
	if strings.builder_len(sb^) >= OFFICE_MAX_OUTPUT_BYTES {
		truncated^ = true
		return
	}
	strings.write_byte(sb, b)
}

@(private = "file")
office_xml_decode_into :: proc(sb: ^strings.Builder, raw: string, truncated: ^bool) {
	i := 0
	for i < len(raw) && !truncated^ {
		amp := strings.index_byte(raw[i:], '&')
		if amp < 0 {
			office_out_append(sb, raw[i:], truncated)
			return
		}
		if amp > 0 do office_out_append(sb, raw[i:i + amp], truncated)
		i += amp
		semi := strings.index_byte(raw[i:], ';')
		if semi < 0 || semi > 12 {
			office_out_byte(sb, '&', truncated)
			i += 1
			continue
		}
		ent := raw[i + 1:i + semi]
		i += semi + 1
		switch ent {
		case "amp":  office_out_byte(sb, '&', truncated)
		case "lt":   office_out_byte(sb, '<', truncated)
		case "gt":   office_out_byte(sb, '>', truncated)
		case "quot": office_out_byte(sb, '"', truncated)
		case "apos": office_out_byte(sb, '\'', truncated)
		case:
			if strings.has_prefix(ent, "#x") || strings.has_prefix(ent, "#X") {
				if cp, ok := strconv.parse_u64_of_base(ent[2:], 16); ok && cp > 0 && cp <= 0x10ffff {
					buf, n := utf8.encode_rune(rune(cp))
					office_out_append(sb, string(buf[:n]), truncated)
				}
			} else if strings.has_prefix(ent, "#") {
				if cp, ok := strconv.parse_u64_of_base(ent[1:], 10); ok && cp > 0 && cp <= 0x10ffff {
					buf, n := utf8.encode_rune(rune(cp))
					office_out_append(sb, string(buf[:n]), truncated)
				}
			} else {
				office_out_byte(sb, '&', truncated)
				office_out_append(sb, ent, truncated)
				office_out_byte(sb, ';', truncated)
			}
		}
	}
}

@(private = "file")
office_xml_decode_str :: proc(raw: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(raw, '&') < 0 do return strings.clone(raw, allocator)
	sb := strings.builder_make(allocator)
	trunc := false
	office_xml_decode_into(&sb, raw, &trunc)
	return strings.to_string(sb)
}

@(private = "file")
office_xml_local :: proc(tag: string) -> string {
	if colon := strings.last_index_byte(tag, ':'); colon >= 0 && colon + 1 < len(tag) {
		return tag[colon + 1:]
	}
	return tag
}

// Parses the next XML tag starting at `xml[pos] == '<'`, advancing `pos` past `>`.
// Handles comments (`<!-- ... -->`), CDATA (`<![CDATA[ ... ]]>`), and PI (`<? ... ?>`).
@(private = "file")
Office_Xml_Tok :: enum u8 {
	None,
	Open,
	Close,
	Self_Close,
	Text,
}

@(private = "file")
office_xml_next :: proc(xml: string, pos: ^int) -> (kind: Office_Xml_Tok, name: string, body: string) {
	if pos^ >= len(xml) do return .None, "", ""
	if xml[pos^] != '<' {
		lt := strings.index_byte(xml[pos^:], '<')
		end := lt < 0 ? len(xml) : pos^ + lt
		txt := xml[pos^:end]
		pos^ = end
		return .Text, "", txt
	}
	// Comment
	if strings.has_prefix(xml[pos^:], "<!--") {
		end := strings.index(xml[pos^ + 4:], "-->")
		pos^ = end < 0 ? len(xml) : pos^ + 4 + end + 3
		return office_xml_next(xml, pos)
	}
	// CDATA
	if strings.has_prefix(xml[pos^:], "<![CDATA[") {
		start := pos^ + 9
		end := strings.index(xml[start:], "]]>")
		if end < 0 {
			pos^ = len(xml)
			return .Text, "", xml[start:]
		}
		pos^ = start + end + 3
		return .Text, "", xml[start:start + end]
	}
	// Processing instruction or DOCTYPE
	if pos^ + 1 < len(xml) && (xml[pos^ + 1] == '?' || xml[pos^ + 1] == '!') {
		gt := strings.index_byte(xml[pos^:], '>')
		pos^ = gt < 0 ? len(xml) : pos^ + gt + 1
		return office_xml_next(xml, pos)
	}
	// Element tag: respect quoted attribute values when searching for '>'.
	i := pos^ + 1
	quote: u8 = 0
	for i < len(xml) {
		c := xml[i]
		if quote != 0 {
			if c == quote do quote = 0
		} else if c == '"' || c == '\'' {
			quote = c
		} else if c == '>' {
			break
		}
		i += 1
	}
	if i >= len(xml) {
		pos^ = len(xml)
		return .None, "", ""
	}
	inner := strings.trim_space(xml[pos^ + 1:i])
	pos^ = i + 1
	if len(inner) == 0 do return office_xml_next(xml, pos)
	if inner[0] == '/' {
		nm := strings.trim_space(inner[1:])
		if sp := strings.index_any(nm, " \t\r\n"); sp >= 0 do nm = nm[:sp]
		return .Close, office_xml_local(nm), ""
	}
	self_close := false
	if inner[len(inner) - 1] == '/' {
		self_close = true
		inner = strings.trim_right_space(inner[:len(inner) - 1])
	}
	nm := inner
	attrs := ""
	if sp := strings.index_any(inner, " \t\r\n"); sp >= 0 {
		nm = inner[:sp]
		attrs = inner[sp + 1:]
	}
	return self_close ? .Self_Close : .Open, office_xml_local(nm), attrs
}

@(private = "file")
office_xml_attr :: proc(attrs, wanted: string) -> (val: string, ok: bool) {
	i := 0
	for i < len(attrs) {
		for i < len(attrs) && attrs[i] <= ' ' do i += 1
		if i >= len(attrs) do break
		ks := i
		for i < len(attrs) && attrs[i] > ' ' && attrs[i] != '=' do i += 1
		key := attrs[ks:i]
		for i < len(attrs) && attrs[i] <= ' ' do i += 1
		if i >= len(attrs) || attrs[i] != '=' do continue
		i += 1
		for i < len(attrs) && attrs[i] <= ' ' do i += 1
		if i >= len(attrs) || (attrs[i] != '"' && attrs[i] != '\'') do continue
		q := attrs[i]
		i += 1
		vs := i
		for i < len(attrs) && attrs[i] != q do i += 1
		v := attrs[vs:i]
		if i < len(attrs) do i += 1
		if key == wanted || office_xml_local(key) == wanted {
			return office_xml_decode_str(v, context.temp_allocator), true
		}
	}
	return "", false
}

// ── Format extractors ────────────────────────────────────────────────────────

@(private = "file")
office_extract_docx_xml :: proc(sb: ^strings.Builder, xml: string, truncated: ^bool) {
	pos := 0
	in_t := false
	del_depth := 0
	cell_idx := 0
	in_row := false
	para_has_text := false

	for !truncated^ {
		kind, name, body := office_xml_next(xml, &pos)
		if kind == .None do break
		switch kind {
		case .Open:
			switch name {
			case "del":
				del_depth += 1
			case "t":
				if del_depth == 0 do in_t = true
			case "tr":
				in_row = true
				cell_idx = 0
			case "tc":
				if in_row && cell_idx > 0 do office_out_byte(sb, '\t', truncated)
				cell_idx += 1
			case "p":
				para_has_text = false
			}
		case .Self_Close:
			if del_depth == 0 {
				switch name {
				case "tab":
					office_out_byte(sb, '\t', truncated)
					para_has_text = true
				case "br", "cr":
					office_out_byte(sb, '\n', truncated)
				}
			}
		case .Close:
			switch name {
			case "del":
				if del_depth > 0 do del_depth -= 1
			case "t":
				in_t = false
			case "p":
				if para_has_text {
					if in_row {
						office_out_byte(sb, ' ', truncated)
					} else {
						office_out_byte(sb, '\n', truncated)
					}
					para_has_text = false
				}
			case "tr":
				if in_row {
					office_out_byte(sb, '\n', truncated)
					in_row = false
				}
			}
		case .Text:
			if in_t && del_depth == 0 && len(body) > 0 {
				office_xml_decode_into(sb, body, truncated)
				para_has_text = true
			}
		case .None:
		}
	}
}

@(private = "file")
office_extract_docx :: proc(data: []u8, entries: []Office_Zip_Entry, sb: ^strings.Builder, truncated: ^bool) -> bool {
	Story :: struct {
		path:  string,
		label: string,
	}
	stories := [?]Story{
		{"word/document.xml", ""},
		{"word/footnotes.xml", "Footnotes"},
		{"word/endnotes.xml", "Endnotes"},
		{"word/comments.xml", "Comments"},
	}
	got_any := false
	for st in stories {
		if truncated^ do break
		e, ok := office_zip_find(entries, st.path)
		if !ok do continue
		raw, rok := office_zip_read_entry(data, e, context.allocator)
		if !rok do continue
		defer delete(raw)
		part := strings.builder_make(context.temp_allocator)
		part_trunc := false
		office_extract_docx_xml(&part, string(raw), &part_trunc)
		text := strings.trim_space(strings.to_string(part))
		if len(text) == 0 do continue
		if strings.builder_len(sb^) > 0 do office_out_append(sb, "\n\n", truncated)
		if len(st.label) > 0 {
			office_out_append(sb, "## ", truncated)
			office_out_append(sb, st.label, truncated)
			office_out_byte(sb, '\n', truncated)
		}
		office_out_append(sb, text, truncated)
		if part_trunc do truncated^ = true
		got_any = true
	}
	return got_any
}

@(private = "file")
office_parse_rels :: proc(xml: string, allocator := context.temp_allocator) -> map[string]string {
	m := make(map[string]string, 16, allocator)
	pos := 0
	for {
		kind, name, attrs := office_xml_next(xml, &pos)
		if kind == .None do break
		if (kind == .Open || kind == .Self_Close) && name == "Relationship" {
			id, ok1 := office_xml_attr(attrs, "Id")
			target, ok2 := office_xml_attr(attrs, "Target")
			if ok1 && ok2 && len(id) > 0 && len(target) > 0 {
				m[strings.clone(id, allocator)] = strings.clone(target, allocator)
			}
		}
	}
	return m
}

@(private = "file")
office_normalize_rel_target :: proc(base_dir, target: string, allocator := context.temp_allocator) -> string {
	t := strings.trim_left(target, "/")
	if strings.has_prefix(target, "/") do return strings.clone(t, allocator)
	// Resolve leading "../" relative to `base_dir` (e.g. ppt/slides + ../notesSlides/notesSlide1.xml -> ppt/notesSlides/notesSlide1.xml)
	dir := strings.trim_right(base_dir, "/")
	for strings.has_prefix(t, "../") {
		t = t[3:]
		if sl := strings.last_index_byte(dir, '/'); sl >= 0 do dir = dir[:sl]
		else do dir = ""
	}
	if len(dir) == 0 do return strings.clone(t, allocator)
	return fmt.aprintf("%s/%s", dir, t, allocator = allocator)
}

@(private = "file")
office_xlsx_parse_shared_strings :: proc(xml: string, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 64, allocator)
	pos := 0
	in_si := false
	in_t := false
	phonetic_depth := 0
	cur := strings.builder_make(context.temp_allocator)
	for {
		kind, name, body := office_xml_next(xml, &pos)
		if kind == .None do break
		switch kind {
		case .Open:
			switch name {
			case "si":
				in_si = true
				strings.builder_reset(&cur)
			case "rPh":
				phonetic_depth += 1
			case "t":
				if in_si && phonetic_depth == 0 do in_t = true
			}
		case .Self_Close:
			if name == "si" do append(&out, strings.clone("", allocator))
		case .Close:
			switch name {
			case "rPh":
				if phonetic_depth > 0 do phonetic_depth -= 1
			case "t":
				in_t = false
			case "si":
				if in_si {
					append(&out, strings.clone(strings.to_string(cur), allocator))
					in_si = false
				}
			}
		case .Text:
			if in_t && in_si && phonetic_depth == 0 {
				trunc := false
				office_xml_decode_into(&cur, body, &trunc)
			}
		case .None:
		}
	}
	return out
}

@(private = "file")
office_extract_xlsx_sheet :: proc(
	sb: ^strings.Builder,
	xml: string,
	shared: []string,
	cells_used: ^int,
	formula_missing: ^bool,
	truncated: ^bool,
) {
	pos := 0
	rows := 0
	in_row := false
	cols_in_row := 0
	in_cell := false
	cell_type := ""
	in_v := false
	in_t := false
	has_f := false
	has_v := false
	row_sb := strings.builder_make(context.temp_allocator)
	cell_sb := strings.builder_make(context.temp_allocator)
	row_non_empty := false

	for !truncated^ {
		kind, name, body := office_xml_next(xml, &pos)
		if kind == .None do break
		switch kind {
		case .Open:
			switch name {
			case "row":
				if rows >= OFFICE_XLSX_MAX_ROWS {
					truncated^ = true
					return
				}
				in_row = true
				cols_in_row = 0
				row_non_empty = false
				strings.builder_reset(&row_sb)
			case "c":
				if !in_row do continue
				if cells_used^ >= OFFICE_XLSX_MAX_CELLS {
					truncated^ = true
					return
				}
				in_cell = true
				cell_type, _ = office_xml_attr(body, "t")
				has_f = false
				has_v = false
				in_v = false
				in_t = false
				strings.builder_reset(&cell_sb)
			case "f":
				if in_cell do has_f = true
			case "v":
				if in_cell {
					in_v = true
					has_v = true
				}
			case "t":
				if in_cell && cell_type == "inlineStr" do in_t = true
			}
		case .Self_Close:
			if in_cell && name == "f" do has_f = true
		case .Close:
			switch name {
			case "v":
				in_v = false
			case "t":
				in_t = false
			case "c":
				if !in_cell do continue
				in_cell = false
				cells_used^ += 1
				if cols_in_row >= OFFICE_XLSX_MAX_COLS do continue
				val := strings.to_string(cell_sb)
				if cell_type == "s" {
					if idx, ok := strconv.parse_int(strings.trim_space(val), 10); ok && idx >= 0 && idx < len(shared) {
						val = shared[idx]
					} else {
						val = ""
					}
				} else if cell_type == "b" {
					val = strings.trim_space(val) == "1" ? "TRUE" : "FALSE"
				} else if has_f && !has_v && len(val) == 0 {
					formula_missing^ = true
				}
				if cols_in_row > 0 do strings.write_byte(&row_sb, '\t')
				// Keep single-line TSV rows readable by collapsing internal newlines.
				for bi in 0 ..< len(val) {
					ch := val[bi]
					if ch == '\r' || ch == '\n' || ch == '\t' do strings.write_byte(&row_sb, ' ')
					else do strings.write_byte(&row_sb, ch)
				}
				if len(strings.trim_space(val)) > 0 do row_non_empty = true
				cols_in_row += 1
			case "row":
				if in_row {
					in_row = false
					if row_non_empty {
						office_out_append(sb, strings.trim_right(strings.to_string(row_sb), "\t "), truncated)
						office_out_byte(sb, '\n', truncated)
						rows += 1
					}
				}
			}
		case .Text:
			if (in_v || in_t) && len(body) > 0 {
				trunc := false
				office_xml_decode_into(&cell_sb, body, &trunc)
			}
		case .None:
		}
	}
}

@(private = "file")
office_extract_xlsx :: proc(data: []u8, entries: []Office_Zip_Entry, sb: ^strings.Builder, truncated: ^bool) -> bool {
	shared: [dynamic]string
	defer {
		for s in shared do delete(s)
		delete(shared)
	}
	if se, ok := office_zip_find(entries, "xl/sharedStrings.xml"); ok {
		if raw, rok := office_zip_read_entry(data, se, context.allocator); rok {
			defer delete(raw)
			shared = office_xlsx_parse_shared_strings(string(raw), context.allocator)
		}
	}

	Sheet_Ref :: struct {
		name: string,
		path: string,
	}
	sheets := make([dynamic]Sheet_Ref, 0, 8, context.temp_allocator)
	rels: map[string]string
	if re, ok := office_zip_find(entries, "xl/_rels/workbook.xml.rels"); ok {
		if raw, rok := office_zip_read_entry(data, re, context.allocator); rok {
			defer delete(raw)
			rels = office_parse_rels(string(raw), context.temp_allocator)
		}
	}
	if wb, ok := office_zip_find(entries, "xl/workbook.xml"); ok {
		if raw, rok := office_zip_read_entry(data, wb, context.allocator); rok {
			defer delete(raw)
			pos := 0
			xml := string(raw)
			for {
				kind, name, attrs := office_xml_next(xml, &pos)
				if kind == .None do break
				if (kind == .Open || kind == .Self_Close) && name == "sheet" {
					sname, _ := office_xml_attr(attrs, "name")
					rid, ok_r := office_xml_attr(attrs, "id")
					if ok_r {
						if target, has_t := rels[rid]; has_t {
							p := office_normalize_rel_target("xl", target, context.temp_allocator)
							append(&sheets, Sheet_Ref{name = len(sname) > 0 ? sname : "Sheet", path = p})
						}
					}
				}
			}
		}
	}
	if len(sheets) == 0 {
		for e in entries {
			if strings.has_prefix(e.name, "xl/worksheets/sheet") && strings.has_suffix(e.name, ".xml") {
				append(&sheets, Sheet_Ref{name = att_base_name(e.name), path = e.name})
			}
		}
		slice.sort_by(sheets[:], proc(a, b: Sheet_Ref) -> bool { return a.path < b.path })
	}

	cells_used := 0
	formula_missing := false
	got_any := false
	for sh in sheets {
		if truncated^ do break
		e, ok := office_zip_find(entries, sh.path)
		if !ok do continue
		raw, rok := office_zip_read_entry(data, e, context.allocator)
		if !rok do continue
		defer delete(raw)
		part := strings.builder_make(context.temp_allocator)
		part_trunc := false
		office_extract_xlsx_sheet(&part, string(raw), shared[:], &cells_used, &formula_missing, &part_trunc)
		text := strings.trim_space(strings.to_string(part))
		if len(text) == 0 do continue
		if strings.builder_len(sb^) > 0 do office_out_append(sb, "\n\n", truncated)
		office_out_append(sb, "## ", truncated)
		office_out_append(sb, sh.name, truncated)
		office_out_byte(sb, '\n', truncated)
		office_out_append(sb, text, truncated)
		if part_trunc do truncated^ = true
		got_any = true
	}
	if formula_missing && got_any {
		strings.write_string(sb, "\n\n[Some formulas have no saved result and appear as empty cells.]")
	}
	return got_any
}

@(private = "file")
office_extract_pptx_xml :: proc(sb: ^strings.Builder, xml: string, truncated: ^bool) {
	pos := 0
	in_t := false
	para_has_text := false
	for !truncated^ {
		kind, name, body := office_xml_next(xml, &pos)
		if kind == .None do break
		switch kind {
		case .Open:
			switch name {
			case "p": para_has_text = false
			case "t": in_t = true
			}
		case .Self_Close:
			if name == "br" do office_out_byte(sb, '\n', truncated)
			else if name == "tab" {
				office_out_byte(sb, '\t', truncated)
				para_has_text = true
			}
		case .Close:
			switch name {
			case "t": in_t = false
			case "p":
				if para_has_text {
					office_out_byte(sb, '\n', truncated)
					para_has_text = false
				}
			}
		case .Text:
			if in_t && len(body) > 0 {
				office_xml_decode_into(sb, body, truncated)
				para_has_text = true
			}
		case .None:
		}
	}
}

@(private = "file")
office_extract_pptx :: proc(data: []u8, entries: []Office_Zip_Entry, sb: ^strings.Builder, truncated: ^bool) -> bool {
	Slide_Item :: struct {
		num:   int,
		entry: Office_Zip_Entry,
	}
	slides := make([dynamic]Slide_Item, 0, 16, context.temp_allocator)
	for e in entries {
		if !strings.has_prefix(e.name, "ppt/slides/slide") || !strings.has_suffix(e.name, ".xml") do continue
		mid := e.name[len("ppt/slides/slide"):len(e.name) - len(".xml")]
		num, ok := strconv.parse_int(mid, 10)
		if !ok || num <= 0 do continue
		append(&slides, Slide_Item{num = num, entry = e})
	}
	slice.sort_by(slides[:], proc(a, b: Slide_Item) -> bool { return a.num < b.num })

	got_any := false
	for sl in slides {
		if truncated^ do break
		raw, rok := office_zip_read_entry(data, sl.entry, context.allocator)
		if !rok do continue
		defer delete(raw)
		part := strings.builder_make(context.temp_allocator)
		part_trunc := false
		office_extract_pptx_xml(&part, string(raw), &part_trunc)
		text := strings.trim_space(strings.to_string(part))

		// Speaker notes (optional): check slide rels first, then conventional notesSlideN.xml.
		notes_text := ""
		notes_path := ""
		rels_path := fmt.tprintf("ppt/slides/_rels/slide%d.xml.rels", sl.num)
		if re, ok := office_zip_find(entries, rels_path); ok {
			if rraw, rrok := office_zip_read_entry(data, re, context.allocator); rrok {
				defer delete(rraw)
				rels := office_parse_rels(string(rraw), context.temp_allocator)
				for _, target in rels {
					if strings.contains(target, "notesSlide") {
						notes_path = office_normalize_rel_target("ppt/slides", target, context.temp_allocator)
						break
					}
				}
			}
		}
		if len(notes_path) == 0 do notes_path = fmt.tprintf("ppt/notesSlides/notesSlide%d.xml", sl.num)
		if ne, ok := office_zip_find(entries, notes_path); ok {
			if nraw, nrok := office_zip_read_entry(data, ne, context.allocator); nrok {
				defer delete(nraw)
				npart := strings.builder_make(context.temp_allocator)
				ntrunc := false
				office_extract_pptx_xml(&npart, string(nraw), &ntrunc)
				notes_text = strings.trim_space(strings.to_string(npart))
			}
		}
		if len(text) == 0 && len(notes_text) == 0 do continue
		if strings.builder_len(sb^) > 0 do office_out_append(sb, "\n\n", truncated)
		office_out_append(sb, fmt.tprintf("## Slide %d\n", sl.num), truncated)
		if len(text) > 0 do office_out_append(sb, text, truncated)
		if len(notes_text) > 0 {
			if len(text) > 0 do office_out_append(sb, "\n\n", truncated)
			office_out_append(sb, "Notes:\n", truncated)
			office_out_append(sb, notes_text, truncated)
		}
		if part_trunc do truncated^ = true
		got_any = true
	}
	return got_any
}

// Extracts readable UTF-8 text from `.docx`, `.xlsx`, or `.pptx` raw bytes.
// Caller owns the returned string (allocated with `allocator`).
office_extract_text_bytes :: proc(ext: string, data: []u8, allocator := context.allocator) -> (text: string, ok: bool) {
	if len(data) < 22 || len(data) > OFFICE_MAX_ARCHIVE_BYTES do return "", false
	entries, zok := office_zip_parse(data, context.temp_allocator)
	if !zok || len(entries) == 0 do return "", false

	sb := strings.builder_make(allocator)
	truncated := false
	got := false
	switch strings.to_lower(ext, context.temp_allocator) {
	case ".docx": got = office_extract_docx(data, entries[:], &sb, &truncated)
	case ".xlsx": got = office_extract_xlsx(data, entries[:], &sb, &truncated)
	case ".pptx": got = office_extract_pptx(data, entries[:], &sb, &truncated)
	}
	if !got {
		strings.builder_destroy(&sb)
		return "", false
	}
	if truncated {
		strings.write_string(&sb, "\n\n[Extracted text truncated.]")
	}
	out := strings.trim_right_space(strings.to_string(sb))
	if len(out) == 0 {
		strings.builder_destroy(&sb)
		return "", false
	}
	if len(out) == strings.builder_len(sb) do return out, true
	res := strings.clone(out, allocator)
	strings.builder_destroy(&sb)
	return res, true
}

// ── Cached sidecar (.txt) ────────────────────────────────────────────────────

office_text_cache_dir :: proc(allocator := context.temp_allocator) -> string {
	dir := fmt.aprintf("%s/extracted", diri_ensure_data_dir(), allocator = allocator)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
office_safe_stem :: proc(path: string, allocator := context.temp_allocator) -> string {
	base := att_base_name(path)
	sb := strings.builder_make(allocator)
	for i in 0 ..< min(len(base), 48) {
		b := base[i]
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.' {
			strings.write_byte(&sb, b)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	if strings.builder_len(sb) == 0 do strings.write_string(&sb, "doc")
	return strings.to_string(sb)
}

// Ensures a cached `.txt` sidecar exists for an Office attachment (`.docx`, `.xlsx`, `.pptx`)
// and returns its absolute path. Keyed by source path + size + mtime so edits automatically
// invalidate stale extractions and repeat turns hit cache with a single stat.
office_text_ensure_sidecar :: proc(path: string, allocator := context.temp_allocator) -> (sidecar: string, ok: bool) {
	if len(path) == 0 || !attachment_is_office(path) do return "", false
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type == .Directory || fi.size <= 22 || fi.size > OFFICE_MAX_ARCHIVE_BYTES {
		return "", false
	}
	mtime_ns := time.to_unix_nanoseconds(fi.modification_time)
	key_str := fmt.tprintf("%s\x00%d\x00%d", path, fi.size, mtime_ns)
	digest := hash.fnv64a(transmute([]u8)key_str)

	dir := office_text_cache_dir(context.temp_allocator)
	stem := office_safe_stem(path, context.temp_allocator)
	target := fmt.aprintf("%s/%s-%016x.txt", dir, stem, digest, allocator = allocator)
	if os.exists(target) do return target, true

	raw, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		delete(target, allocator)
		return "", false
	}
	defer delete(raw)

	ext := prompt_audio_ext(path)
	extracted, eok := office_extract_text_bytes(ext, raw, context.allocator)
	if !eok || len(extracted) == 0 {
		delete(extracted)
		delete(target, allocator)
		return "", false
	}
	defer delete(extracted)

	// Atomic publish via temp sibling + rename so concurrent readers never see partial text.
	part := fmt.tprintf("%s.%d.part", target, os.get_pid())
	if werr := os.write_entire_file(part, transmute([]u8)extracted); werr != nil {
		_ = os.remove(part)
		delete(target, allocator)
		return "", false
	}
	if rne := os.rename(part, target); rne != nil {
		_ = os.remove(part)
		if os.exists(target) do return target, true
		delete(target, allocator)
		return "", false
	}
	return target, true
}
