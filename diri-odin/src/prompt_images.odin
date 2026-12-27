package diri

import "core:encoding/base64"
import "core:os"
import "core:strings"

// Native multimodal image blocks for Claude stream-json and ACP (Gemini `agy acp`, etc.).
//
// Each image file is checked by size and magic bytes (not file extension, because pasted or
// downloaded files can carry JPEG bytes under a .png name) and encoded within a per-message
// budget safely below Anthropic's 32 MB request cap. Unreadable, oversized or unsupported
// formats (e.g. BMP, HEIC) are skipped cleanly: the prompt still carries "[Attached files]"
// with the path as a fallback.

PROMPT_IMAGE_MAX_FILE_BYTES :: 16 << 20 // 16 MiB raw per image
PROMPT_IMAGE_MAX_B64_BYTES  :: 24 << 20 // 24 MiB base64 total per user message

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

// Appends Anthropic Messages API image content blocks (`,"type":"image",...`) to `sb`.
// Assumes a leading content block (typically the text block) was already written.
prompt_images_write_claude :: proc(sb: ^strings.Builder, paths: []string, budget: ^int) -> int {
	count := 0
	for p in paths {
		mime, b64, ok := prompt_image_read_encoded(p, budget, context.allocator)
		if !ok do continue
		strings.write_string(sb, `,{"type":"image","source":{"type":"base64","media_type":"`)
		strings.write_string(sb, mime)
		strings.write_string(sb, `","data":"`)
		strings.write_string(sb, b64)
		strings.write_string(sb, `"}}`)
		delete(b64)
		count += 1
	}
	return count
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
