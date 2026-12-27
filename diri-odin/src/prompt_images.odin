package diri

import "core:bytes"
import "core:encoding/base64"
import "core:os"
import "core:strconv"
import "core:strings"

// Native multimodal image & PDF document blocks for Claude stream-json, ACP (Gemini `agy acp`,
// etc.) and remote Codex (`image` data URLs).
//
// Each image file is checked by size and magic bytes (not file extension, because pasted or
// downloaded files can carry JPEG bytes under a .png name) and encoded within a per-message
// budget safely below Anthropic's 32 MB request cap. PDFs are validated by `%PDF-` magic,
// `%%EOF` trailer and a lightweight uncompressed page-tree count (<= 100 pages) before
// inlining as Anthropic `document` blocks. Unreadable, oversized, encrypted, compressed-xref
// or unsupported formats fall back cleanly to the `[Attached files]` path in the prompt.

PROMPT_IMAGE_MAX_FILE_BYTES :: 16 << 20 // 16 MiB raw per image
PROMPT_PDF_MAX_FILE_BYTES   :: 20 << 20 // 20 MiB raw per PDF (also bounded by shared b64 budget)
PROMPT_IMAGE_MAX_B64_BYTES  :: 24 << 20 // 24 MiB base64 total per user message
PROMPT_PDF_MAX_PAGES        :: 100      // Anthropic per-request PDF page cap

attachment_is_pdf :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(low, ".pdf")
}

// Sniffs the MIME type of an inline-supported raster image from its magic bytes.
// Returns "" for anything outside PNG, JPEG, GIF and WebP.
prompt_image_mime_from_bytes :: proc(data: []u8) -> string {
	if len(data) >= 8 &&
	   data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' &&
	   data[4] == 0x0D && data[5] == 0x0A && data[6] == 0x1A && data[7] == 0x0A {
		return "image/png"
	}
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "image/jpeg"
	}
	if len(data) >= 6 &&
	   data[0] == 'G' && data[1] == 'I' && data[2] == 'F' && data[3] == '8' &&
	   (data[4] == '7' || data[4] == '9') && data[5] == 'a' {
		return "image/gif"
	}
	if len(data) >= 12 &&
	   data[0] == 'R' && data[1] == 'I' && data[2] == 'F' && data[3] == 'F' &&
	   data[8] == 'W' && data[9] == 'E' && data[10] == 'B' && data[11] == 'P' {
		return "image/webp"
	}
	return ""
}

@(private = "file")
pdf_is_delim :: proc(b: u8) -> bool {
	if b <= 32 do return true
	switch b {
	case '(', ')', '<', '>', '[', ']', '{', '}', '/', '%':
		return true
	}
	return false
}

// Lightweight PDF page-count estimation without decoding streams.
// Only accepts an explicit, uncompressed page tree whose `/Count` agrees with the visible
// `/Type /Page` objects. Rejects encrypted, compressed-object-stream (`/ObjStm`, `/XRef`),
// incremental-update (`/Prev`), malformed or > 20 MiB files so oversized PDFs never fail an
// Anthropic turn and instead fall back cleanly to `[Attached files]`.
prompt_pdf_estimate_pages :: proc(data: []u8) -> (pages: int, ok: bool) {
	if len(data) < 16 || len(data) > PROMPT_PDF_MAX_FILE_BYTES do return 0, false
	if string(data[:5]) != "%PDF-" do return 0, false
	tail_start := max(0, len(data) - 1024)
	if bytes.index(data[tail_start:], transmute([]u8)string("%%EOF")) < 0 do return 0, false

	page_objs := 0
	max_count := 0
	has_catalog := false
	has_page_tree := false
	previous := ""

	i := 0
	for i < len(data) {
		b := data[i]
		if b == '%' {
			for i < len(data) && data[i] != '\n' && data[i] != '\r' do i += 1
			continue
		}
		if b <= 32 {
			i += 1
			continue
		}
		if previous == "/Type" && b != '/' do return 0, false
		if previous == "/Kids" {
			if b != '[' do return 0, false
			previous = ""
		}
		if b == '(' {
			depth := 1
			i += 1
			for i < len(data) && depth > 0 {
				if data[i] == '\\' {
					i += 2
					continue
				}
				if data[i] == '(' do depth += 1
				else if data[i] == ')' do depth -= 1
				i += 1
			}
			if depth != 0 do return 0, false
			previous = ""
			continue
		}
		if b == '<' && (i + 1 >= len(data) || data[i + 1] != '<') {
			end := bytes.index_byte(data[i + 1:], '>')
			if end < 0 do return 0, false
			i = i + 1 + end + 1
			previous = ""
			continue
		}
		if b == '<' && i + 1 < len(data) && data[i + 1] == '<' {
			i += 2
			previous = ""
			continue
		}
		if pdf_is_delim(b) && b != '/' {
			i += 1
			continue
		}

		start := i
		i += 1
		for i < len(data) && !pdf_is_delim(data[i]) do i += 1
		if i - start > 64 do return 0, false
		tok := string(data[start:i])
		if strings.index_byte(tok, '#') >= 0 do return 0, false
		if tok == "/ObjStm" || tok == "/XRef" || tok == "/Encrypt" || tok == "/Prev" do return 0, false
		if tok == "stream" {
			end := bytes.index(data[i:], transmute([]u8)string("endstream"))
			if end < 0 do return 0, false
			i += end + len("endstream")
			previous = ""
			continue
		}
		if previous == "/Type" {
			if tok == "/Page" do page_objs += 1
			else if tok == "/Catalog" do has_catalog = true
			else if tok == "/Pages" do has_page_tree = true
		} else if previous == "/Count" {
			if len(tok) == 0 || len(tok) > 9 || tok[0] < '1' || tok[0] > '9' do return 0, false
			for ci in 1 ..< len(tok) {
				if tok[ci] < '0' || tok[ci] > '9' do return 0, false
			}
			// A second scalar token means an indirect reference (`5 0 R`), not a direct count.
			next := i
			for next < len(data) {
				if data[next] <= 32 {
					next += 1
				} else if data[next] == '%' {
					for next < len(data) && data[next] != '\n' && data[next] != '\r' do next += 1
				} else {
					break
				}
			}
			if next < len(data) && !pdf_is_delim(data[next]) do return 0, false
			n, parsed := strconv.parse_int(tok, 10)
			if !parsed || n <= 0 do return 0, false
			if n > max_count do max_count = n
		}
		previous = tok
	}
	if !has_catalog || !has_page_tree || page_objs <= 0 || max_count != page_objs {
		return 0, false
	}
	return page_objs, true
}

// Image attachment paths joined with '\n', preserving attachment order.
prompt_image_paths_nl :: proc(attachments: []string, allocator := context.allocator) -> string {
	if len(attachments) == 0 do return ""
	sb := strings.builder_make(context.temp_allocator)
	for p in attachments {
		if !attachment_is_image(p) do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, p)
	}
	if strings.builder_len(sb) == 0 do return ""
	return strings.clone(strings.to_string(sb), allocator)
}

// Reads and base64-encodes one image file if it is a supported format and fits within `budget`.
// Caller owns `b64` (allocated with `allocator`).
prompt_image_read_encoded :: proc(path: string, budget: ^int, allocator := context.allocator) -> (mime, b64: string, ok: bool) {
	if len(path) == 0 || !attachment_is_image(path) do return "", "", false
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type == .Directory || fi.size <= 0 || fi.size > PROMPT_IMAGE_MAX_FILE_BYTES {
		return "", "", false
	}
	est := int(4 * ((fi.size + 2) / 3) + 128)
	if budget != nil && est > budget^ do return "", "", false

	raw, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return "", "", false
	defer delete(raw)

	mime = prompt_image_mime_from_bytes(raw)
	if len(mime) == 0 do return "", "", false

	enc, berr := base64.encode(raw, allocator = allocator)
	if berr != nil || len(enc) == 0 {
		delete(enc, allocator)
		return "", "", false
	}
	if budget != nil do budget^ -= len(enc) + 128
	return mime, enc, true
}

// Lightweight check that `path` is a readable raster image within size limits, sniffing MIME
// from only the first 12 bytes so large images are not loaded into memory just to validate.
prompt_image_sniff_file :: proc(path: string) -> (mime: string, size: i64, ok: bool) {
	if len(path) == 0 || !attachment_is_image(path) do return "", 0, false
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type == .Directory || fi.size <= 0 || fi.size > PROMPT_IMAGE_MAX_FILE_BYTES {
		return "", 0, false
	}
	f, oerr := os.open(path)
	if oerr != nil do return "", 0, false
	defer os.close(f)
	hdr: [12]u8
	n, rerr := os.read(f, hdr[:])
	if rerr != nil || n < 3 do return "", 0, false
	m := prompt_image_mime_from_bytes(hdr[:n])
	if len(m) == 0 do return "", 0, false
	return m, fi.size, true
}

// Validates that `path` is a readable, uncompressed PDF within size and `max_pages` limits.
prompt_pdf_validate_file :: proc(path: string, max_pages: int) -> (size: i64, pages: int, ok: bool) {
	if len(path) == 0 || !attachment_is_pdf(path) || max_pages <= 0 do return 0, 0, false
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type == .Directory || fi.size <= 0 || fi.size > PROMPT_PDF_MAX_FILE_BYTES {
		return 0, 0, false
	}
	raw, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return 0, 0, false
	defer delete(raw)
	est_pages, pok := prompt_pdf_estimate_pages(raw)
	if !pok || est_pages <= 0 || est_pages > max_pages do return 0, 0, false
	return fi.size, est_pages, true
}

// Reads, validates and base64-encodes one PDF file if its page count is known and fits within
// both `budget` (base64 bytes) and `pages_left` (<= PROMPT_PDF_MAX_PAGES).
// Caller owns `b64` (allocated with `allocator`).
prompt_pdf_read_encoded :: proc(path: string, budget: ^int, pages_left: ^int, allocator := context.allocator) -> (b64: string, pages: int, ok: bool) {
	if len(path) == 0 || !attachment_is_pdf(path) do return "", 0, false
	if pages_left != nil && pages_left^ <= 0 do return "", 0, false
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type == .Directory || fi.size <= 0 || fi.size > PROMPT_PDF_MAX_FILE_BYTES {
		return "", 0, false
	}
	est := int(4 * ((fi.size + 2) / 3) + 128)
	if budget != nil && est > budget^ do return "", 0, false

	raw, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return "", 0, false
	defer delete(raw)

	est_pages, pok := prompt_pdf_estimate_pages(raw)
	if !pok || est_pages <= 0 do return "", 0, false
	if pages_left != nil && est_pages > pages_left^ do return "", 0, false

	enc, berr := base64.encode(raw, allocator = allocator)
	if berr != nil || len(enc) == 0 {
		delete(enc, allocator)
		return "", 0, false
	}
	if budget != nil && len(enc) + 128 > budget^ {
		delete(enc, allocator)
		return "", 0, false
	}
	if budget != nil do budget^ -= len(enc) + 128
	if pages_left != nil do pages_left^ -= est_pages
	return enc, est_pages, true
}

// Writes Anthropic Messages API image & PDF document content blocks into `sb` in attachment
// order, reserving image bytes first so images are never crowded out by an earlier large PDF.
// Uses `need_comma^` to decide whether to emit a leading `,` before each block.
prompt_media_write_claude :: proc(sb: ^strings.Builder, paths: []string, budget: ^int, pages_left: ^int, need_comma: ^bool) -> int {
	if len(paths) == 0 do return 0
	Pre_Img :: struct {
		idx:  int,
		mime: string,
		b64:  string,
	}
	imgs := make([dynamic]Pre_Img, 0, len(paths), context.allocator)
	defer {
		for it in imgs do delete(it.b64)
		delete(imgs)
	}
	// Pass 1: reserve and encode raster images first.
	for p, i in paths {
		if !attachment_is_image(p) do continue
		mime, b64, ok := prompt_image_read_encoded(p, budget, context.allocator)
		if !ok do continue
		append(&imgs, Pre_Img{idx = i, mime = mime, b64 = b64})
	}
	// Pass 2: emit images and PDF documents in original attachment order.
	count := 0
	img_cursor := 0
	for p, i in paths {
		if img_cursor < len(imgs) && imgs[img_cursor].idx == i {
			it := imgs[img_cursor]
			img_cursor += 1
			if need_comma^ do strings.write_byte(sb, ',')
			need_comma^ = true
			strings.write_string(sb, `{"type":"image","source":{"type":"base64","media_type":"`)
			strings.write_string(sb, it.mime)
			strings.write_string(sb, `","data":"`)
			strings.write_string(sb, it.b64)
			strings.write_string(sb, `"}}`)
			count += 1
			continue
		}
		if attachment_is_pdf(p) {
			b64, _, ok := prompt_pdf_read_encoded(p, budget, pages_left, context.allocator)
			if !ok do continue
			if need_comma^ do strings.write_byte(sb, ',')
			need_comma^ = true
			strings.write_string(sb, `{"type":"document","source":{"type":"base64","media_type":"application/pdf","data":"`)
			strings.write_string(sb, b64)
			strings.write_string(sb, `"}}`)
			delete(b64)
			count += 1
		}
	}
	return count
}

// Appends Anthropic Messages API image/document content blocks (`,"type":"image"|"document",...`)
// to `sb`. Assumes a leading content block was already written.
prompt_images_write_claude :: proc(sb: ^strings.Builder, paths: []string, budget: ^int) -> int {
	pages_left := PROMPT_PDF_MAX_PAGES
	need_comma := true
	return prompt_media_write_claude(sb, paths, budget, &pages_left, &need_comma)
}

// Appends ACP v1 image content blocks (`,"type":"image","data":...,"mimeType":...`) from a
// newline-separated list of image paths. Assumes a leading content block was already written.
prompt_images_write_acp_nl :: proc(sb: ^strings.Builder, images_nl: string, budget: ^int) -> int {
	count := 0
	rest := images_nl
	for p in strings.split_lines_iterator(&rest) {
		mime, b64, ok := prompt_image_read_encoded(p, budget, context.allocator)
		if !ok do continue
		strings.write_string(sb, `,{"type":"image","data":"`)
		strings.write_string(sb, b64)
		strings.write_string(sb, `","mimeType":"`)
		strings.write_string(sb, mime)
		strings.write_string(sb, `"}`)
		delete(b64)
		count += 1
	}
	return count
}

// Slice convenience wrapper for ACP image blocks.
prompt_images_write_acp :: proc(sb: ^strings.Builder, paths: []string, budget: ^int) -> int {
	return prompt_images_write_acp_nl(sb, prompt_image_paths_nl(paths, context.temp_allocator), budget)
}

// Appends Codex remote `{"type":"image","url":"data:<mime>;base64,..."}` input items from a
// newline-separated list of local image paths so pasted screenshots work over SSH.
prompt_images_write_codex_data_urls_nl :: proc(sb: ^strings.Builder, images_nl: string, budget: ^int) -> int {
	count := 0
	rest := images_nl
	for p in strings.split_lines_iterator(&rest) {
		mime, b64, ok := prompt_image_read_encoded(p, budget, context.allocator)
		if !ok do continue
		strings.write_string(sb, `,{"type":"image","url":"data:`)
		strings.write_string(sb, mime)
		strings.write_string(sb, `;base64,`)
		strings.write_string(sb, b64)
		strings.write_string(sb, `"}`)
		delete(b64)
		count += 1
	}
	return count
}
