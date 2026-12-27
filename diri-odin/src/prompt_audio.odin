package diri

import "core:bytes"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:math/bits"
import "core:os"
import "core:strings"

// Native audio attachment validation & wire encoding for ACP (Gemini `agy acp`, etc.) and Codex.
//
// ACP: checks `promptCapabilities.audio` and attaches `.wav` / `.m4a` clips as ACP v1
// `{"type":"audio","data":"<b64>","mimeType":"..."}` blocks after magic-header verification
// within a 10 MiB raw budget per turn.
//
// Codex: when the active model advertises audio input (`.Audio in spec.supports`) and the turn
// runs locally, validates `.wav`/`.mp3`/`.m4a`/`.ogg`/`.webm` clips by container/codec headers
// (rejecting video-bearing MP4/Ogg/WebM) and enforces Codex's 50 MiB encoded / 64 MiB decoded
// 24 kHz PCM16 budgets before emitting `{"type":"localAudio","path":"..."}` items.

PROMPT_ACP_AUDIO_MAX_BYTES         :: 10 << 20 // 10 MiB raw total per ACP turn
PROMPT_CODEX_AUDIO_ENCODED_BUDGET  :: 50 << 20 // 50 MiB encoded budget per Codex turn
PROMPT_CODEX_AUDIO_FILE_BUDGET     :: ((PROMPT_CODEX_AUDIO_ENCODED_BUDGET - 24) / 4) * 3
PROMPT_CODEX_AUDIO_DECODED_BUDGET  :: 64 << 20 // 64 MiB decoded 24 kHz PCM16 budget per Codex turn

attachment_is_audio :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(low, ".wav") ||
		strings.has_suffix(low, ".m4a") ||
		strings.has_suffix(low, ".mp3") ||
		strings.has_suffix(low, ".ogg") ||
		strings.has_suffix(low, ".aac") ||
		strings.has_suffix(low, ".flac")
}

attachment_is_acp_audio :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(low, ".wav") || strings.has_suffix(low, ".m4a")
}

attachment_is_codex_audio :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(low, ".wav") ||
		strings.has_suffix(low, ".mp3") ||
		strings.has_suffix(low, ".m4a") ||
		strings.has_suffix(low, ".ogg") ||
		strings.has_suffix(low, ".webm")
}

prompt_audio_ext :: proc(path: string) -> string {
	low := strings.to_lower(path, context.temp_allocator)
	if dot := strings.last_index_byte(low, '.'); dot >= 0 {
		return low[dot:]
	}
	return ""
}

// ACP audio attachment paths joined with '\n', preserving attachment order.
prompt_audio_paths_nl :: proc(attachments: []string, allocator := context.allocator) -> string {
	if len(attachments) == 0 do return ""
	sb := strings.builder_make(context.temp_allocator)
	for p in attachments {
		if !attachment_is_acp_audio(p) do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, p)
	}
	if strings.builder_len(sb) == 0 do return ""
	return strings.clone(strings.to_string(sb), allocator)
}

// Codex audio attachment paths joined with '\n', preserving attachment order.
prompt_codex_audio_paths_nl :: proc(attachments: []string, allocator := context.allocator) -> string {
	if len(attachments) == 0 do return ""
	sb := strings.builder_make(context.temp_allocator)
	for p in attachments {
		if !attachment_is_codex_audio(p) do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, p)
	}
	if strings.builder_len(sb) == 0 do return ""
	return strings.clone(strings.to_string(sb), allocator)
}

// ── Magic-header & container validators ──────────────────────────────────────

prompt_audio_has_wav_header :: proc(data: []u8, file_size: i64) -> bool {
	if file_size <= 44 || len(data) < 12 do return false
	if string(data[0:4]) != "RIFF" || string(data[8:12]) != "WAVE" do return false
	riff_len, ok := endian.get_u32(data[4:8], .Little)
	if !ok do return false
	return riff_len == 0xffffffff || i64(riff_len) + 8 <= file_size
}

prompt_audio_has_wav_audio :: proc(data: []u8) -> bool {
	if !prompt_audio_has_wav_header(data, i64(len(data))) do return false
	riff_size, _ := endian.get_u32(data[4:8], .Little)
	end := riff_size == 0xffffffff ? len(data) : int(riff_size) + 8
	if end > len(data) do end = len(data)
	block_align := 0
	offset := 12
	for chunks := 0; offset + 8 <= end && chunks < 64; chunks += 1 {
		tag := string(data[offset:offset + 4])
		sz32, _ := endian.get_u32(data[offset + 4:offset + 8], .Little)
		size := int(sz32)
		offset += 8
		if tag == "data" {
			length := (sz32 == 0xffffffff && riff_size == 0xffffffff) ? (end - offset) : size
			return block_align > 0 && length >= block_align && offset + length <= end
		}
		if offset + size > end do return false
		if tag == "fmt " && size >= 16 && offset + 14 <= len(data) {
			ba, _ := endian.get_u16(data[offset + 12:offset + 14], .Little)
			block_align = int(ba)
		}
		offset += size + (size & 1) // RIFF pads odd-sized chunks to even length
	}
	return false
}

// Walks ISO BMFF boxes in memory: requires leading `ftyp`, a `moov` box, at least one `soun`
// track handler, and zero `vide` track handlers (so phone videos renamed .m4a are rejected).
prompt_audio_is_mp4_bytes :: proc(data: []u8) -> bool {
	if len(data) < 16 do return false
	size := u64(len(data))
	at: u64 = 0
	has_audio := false
	has_moov := false
	movie_end: u64 = 0
	for boxes := 0; boxes < 48; boxes += 1 {
		limit := has_moov ? movie_end : size
		if at >= limit do break
		if at + 8 > limit || at + 8 > size do return false
		b := data[at:]
		sz32, _ := endian.get_u32(b[0:4], .Big)
		typ := string(b[4:8])
		hdr_len: u64 = sz32 == 1 ? 16 : 8
		if hdr_len == 16 && u64(len(b)) < 16 do return false
		big_len: u64
		if hdr_len == 16 {
			v64, _ := endian.get_u64(b[8:16], .Big)
			big_len = v64
		} else if sz32 == 0 && !has_moov {
			big_len = limit - at
		} else {
			big_len = u64(sz32)
		}
		if big_len < hdr_len || big_len > limit - at do return false
		if at == 0 && typ != "ftyp" do return false
		if typ == "moov" {
			if has_moov do return false
			has_moov = true
			movie_end = at + big_len
		}
		if has_moov && typ == "hdlr" {
			if big_len < hdr_len + 12 || u64(len(b)) < hdr_len + 12 do return false
			handler := string(b[hdr_len + 8:hdr_len + 12])
			if handler == "vide" do return false
			if handler == "soun" do has_audio = true
		}
		if typ == "moov" || typ == "trak" || typ == "mdia" {
			at += hdr_len
		} else {
			at += big_len
		}
	}
	return has_moov && at == movie_end && has_audio
}

// Streaming ISO BMFF check over an open file so large .m4a files never load full media bytes
// just to inspect the `moov` box at the tail.
@(private = "file")
audio_is_mp4_file :: proc(f: ^os.File, file_size: i64) -> bool {
	if file_size < 16 do return false
	size := u64(file_size)
	at: u64 = 0
	has_audio := false
	has_moov := false
	movie_end: u64 = 0
	win_start: u64 = 0
	win_len: u64 = 0
	buf: [4096]u8

	for boxes := 0; boxes < 48; boxes += 1 {
		limit := has_moov ? movie_end : size
		if at >= limit do break
		if win_len == 0 || at < win_start || at + 28 > win_start + win_len {
			if _, serr := os.seek(f, i64(at), .Start); serr != nil do return false
			n, rerr := os.read(f, buf[:])
			if (rerr != nil && n < 8) || n < 8 do return false
			win_start = at
			win_len = u64(n)
		}
		off := at - win_start
		b := buf[off:win_len]
		if len(b) < 8 do return false
		sz32, _ := endian.get_u32(b[0:4], .Big)
		typ := string(b[4:8])
		hdr_len: u64 = sz32 == 1 ? 16 : 8
		if hdr_len == 16 && u64(len(b)) < 16 do return false
		big_len: u64
		if hdr_len == 16 {
			v64, _ := endian.get_u64(b[8:16], .Big)
			big_len = v64
		} else if sz32 == 0 && !has_moov {
			big_len = limit - at
		} else {
			big_len = u64(sz32)
		}
		if big_len < hdr_len || big_len > limit - at do return false
		if at == 0 && typ != "ftyp" do return false
		if typ == "moov" {
			if has_moov do return false
			has_moov = true
			movie_end = at + big_len
		}
		if has_moov && typ == "hdlr" {
			if big_len < hdr_len + 12 || u64(len(b)) < hdr_len + 12 do return false
			handler := string(b[hdr_len + 8:hdr_len + 12])
			if handler == "vide" do return false
			if handler == "soun" do has_audio = true
		}
		if typ == "moov" || typ == "trak" || typ == "mdia" {
			at += hdr_len
		} else {
			at += big_len
		}
	}
	return has_moov && at == movie_end && has_audio
}

@(private = "file")
audio_mp3_start :: proc(data: []u8) -> int {
	if len(data) < 10 || data[0] != 'I' || data[1] != 'D' || data[2] != '3' do return 0
	tag_size := (int(data[6] & 0x7f) << 21) | (int(data[7] & 0x7f) << 14) | (int(data[8] & 0x7f) << 7) | int(data[9] & 0x7f)
	footer := (data[3] == 4 && (data[5] & 0x10) != 0) ? 10 : 0
	return 10 + tag_size + footer
}

@(private = "file")
audio_mp3_frame_header_ok :: proc(b: []u8) -> bool {
	if len(b) < 4 do return false
	if b[0] != 0xff || (b[1] & 0xe0) != 0xe0 do return false
	version := (b[1] >> 3) & 0x03
	layer := (b[1] >> 1) & 0x03
	bitrate := (b[2] >> 4) & 0x0f
	sample_rate := (b[2] >> 2) & 0x03
	return version != 1 && layer != 0 && bitrate != 0x0f && sample_rate != 0x03
}

prompt_audio_is_mp3_bytes :: proc(data: []u8) -> bool {
	start := audio_mp3_start(data)
	if start >= len(data) do return false
	return audio_mp3_frame_header_ok(data[start:])
}

prompt_audio_is_ogg_bytes :: proc(data: []u8) -> bool {
	if len(data) < 28 do return false
	if string(data[0:4]) != "OggS" || data[4] != 0 || data[5] != 2 do return false
	seg_cnt := int(data[26])
	pkt := 27 + seg_cnt
	if seg_cnt == 0 || pkt + 8 > len(data) || data[27] < 8 do return false
	end := pkt
	for i in 27 ..< pkt do end += int(data[i])
	// A second beginning-of-stream page can introduce a video track.
	if end + 27 > len(data) || string(data[end:end + 4]) != "OggS" || (data[end + 5] & 2) != 0 {
		return false
	}
	sig := string(data[pkt:pkt + 8])
	return sig == "OpusHead" ||
		strings.has_prefix(sig, "\x01vorbis") ||
		strings.has_prefix(sig, "\x7fFLAC") ||
		sig == "Speex   "
}

@(private = "file")
ebml_read_elem :: proc(data: []u8, at: int) -> (id: u32, start, end: int, unknown_size: bool, ok: bool) {
	if at >= len(data) || data[at] == 0 do return 0, 0, 0, false, false
	id_len := int(bits.count_leading_zeros(data[at])) + 1
	size_at := at + id_len
	if id_len > 4 || size_at >= len(data) || data[size_at] == 0 do return 0, 0, 0, false, false
	size_len := int(bits.count_leading_zeros(data[size_at])) + 1
	start = size_at + size_len
	if size_len > 8 || start > len(data) do return 0, 0, 0, false, false
	for i in 0 ..< id_len do id = (id << 8) | u32(data[at + i])
	sz: u64 = u64(data[size_at] & (u8(0xff) >> u8(size_len)))
	for i in size_at + 1 ..< start do sz = (sz << 8) | u64(data[i])
	all_ones: u64 = (u64(1) << u64(7 * size_len)) - 1
	if sz == all_ones {
		return id, start, len(data), true, true
	}
	if sz > u64(len(data) - start) do return 0, 0, 0, false, false
	return id, start, start + int(sz), false, true
}

prompt_audio_is_webm_bytes :: proc(data: []u8) -> bool {
	hid, hstart, hend, hunk, hok := ebml_read_elem(data, 0)
	if !hok || hunk || hid != 0x1a45dfa3 do return false
	if bytes.index(data[hstart:hend], transmute([]u8)string("webm")) < 0 do return false
	sid, sstart, send, _, sok := ebml_read_elem(data, hend)
	if !sok || sid != 0x18538067 do return false
	at := sstart
	for at < send {
		eid, estart, eend, eunk, eok := ebml_read_elem(data, at)
		if !eok || eunk || eend > send do return false
		at = eend
		if eid != 0x1654ae6b do continue // Tracks
		has_audio := false
		pos := estart
		for pos < eend {
			fid, fstart, fend, funk, fok := ebml_read_elem(data, pos)
			if !fok || funk || fend > eend do return false
			if fid == 0xae { // TrackEntry
				pos = fstart
				continue
			}
			pos = fend
			if fid == 0x83 { // TrackType (2 == audio)
				w := fend - fstart
				if w < 1 || w > 4 do return false
				tval: u32 = 0
				for k in fstart ..< fend do tval = (tval << 8) | u32(data[k])
				if tval != 2 do return false
				has_audio = true
			}
		}
		return has_audio
	}
	return false
}

// Estimates decoded 24 kHz PCM16 size for WAV; other formats use disk size.
@(private = "file")
audio_codex_decoded_bytes :: proc(f: ^os.File, ext: string, file_size: i64) -> i64 {
	if ext != ".wav" do return file_size
	byte_rate: u32 = 0
	at: i64 = 12
	hdr: [24]u8
	for chunks := 0; at + 8 <= file_size && chunks < 64; chunks += 1 {
		if _, serr := os.seek(f, at, .Start); serr != nil do return file_size
		n, _ := os.read(f, hdr[:])
		if n < 8 do return file_size
		tag := string(hdr[0:4])
		clen, _ := endian.get_u32(hdr[4:8], .Little)
		if tag == "fmt " && n >= 20 {
			byte_rate, _ = endian.get_u32(hdr[16:20], .Little)
		}
		if tag == "data" {
			if byte_rate == 0 do return file_size
			data_len: i64 = (clen == 0 || at + 8 + i64(clen) > file_size) ? (file_size - at - 8) : i64(clen)
			if data_len <= 0 do return file_size
			// ceil(data_len * 24000 / byte_rate) * 2
			samples := (data_len * 24_000 + i64(byte_rate) - 1) / i64(byte_rate)
			return samples * 2
		}
		at += 8 + i64(clen) + i64(clen & 1)
	}
	return file_size
}

@(private = "file")
audio_validate_codex_file :: proc(path: string) -> (size, decoded: i64, ok: bool) {
	ext := prompt_audio_ext(path)
	if len(ext) == 0 do return 0, 0, false
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type == .Directory || fi.size <= 12 do return 0, 0, false
	size = fi.size
	f, oerr := os.open(path)
	if oerr != nil do return 0, 0, false
	defer os.close(f)

	valid := false
	switch ext {
	case ".m4a":
		valid = audio_is_mp4_file(f, size)
	case ".wav":
		hdr: [4096]u8
		n, _ := os.read(f, hdr[:])
		valid = n >= 12 && prompt_audio_has_wav_header(hdr[:n], size)
	case ".mp3":
		hdr: [2048]u8
		n, _ := os.read(f, hdr[:])
		if n >= 12 {
			start := audio_mp3_start(hdr[:n])
			if start == 0 {
				valid = audio_mp3_frame_header_ok(hdr[:n])
			} else if i64(start) < size {
				if start < n {
					valid = audio_mp3_frame_header_ok(hdr[start:n])
				} else if _, sek := os.seek(f, i64(start), .Start); sek == nil {
					m, _ := os.read(f, hdr[:])
					valid = m >= 4 && audio_mp3_frame_header_ok(hdr[:m])
				}
			}
		}
	case ".ogg":
		hdr: [2048]u8
		n, _ := os.read(f, hdr[:])
		valid = n >= 28 && prompt_audio_is_ogg_bytes(hdr[:n])
	case ".webm":
		buf := make([]u8, min(int(size), 64 * 1024), context.allocator)
		defer delete(buf)
		n, _ := os.read(f, buf)
		valid = n >= 16 && prompt_audio_is_webm_bytes(buf[:n])
	}
	if !valid do return 0, 0, false
	decoded = audio_codex_decoded_bytes(f, ext, size)
	return size, decoded, true
}

// ── Wire encoders ────────────────────────────────────────────────────────────

// Reads, validates and base64-encodes one ACP `.wav`/`.m4a` file within `budget` (raw bytes).
// Caller owns `b64` (allocated with `allocator`).
prompt_audio_read_acp_encoded :: proc(path: string, budget: ^int, allocator := context.allocator) -> (mime, b64: string, ok: bool) {
	if len(path) == 0 || !attachment_is_acp_audio(path) do return "", "", false
	ext := prompt_audio_ext(path)
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type == .Directory || fi.size <= 12 || fi.size > PROMPT_ACP_AUDIO_MAX_BYTES {
		return "", "", false
	}
	if ext == ".wav" && fi.size <= 44 do return "", "", false
	if budget != nil && int(fi.size) > budget^ do return "", "", false

	raw, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return "", "", false
	defer delete(raw)

	switch ext {
	case ".wav":
		if !prompt_audio_has_wav_audio(raw) do return "", "", false
		mime = "audio/wav"
	case ".m4a":
		if !prompt_audio_is_mp4_bytes(raw) do return "", "", false
		mime = "audio/mp4"
	case:
		return "", "", false
	}

	enc, berr := base64.encode(raw, allocator = allocator)
	if berr != nil || len(enc) == 0 {
		delete(enc, allocator)
		return "", "", false
	}
	if budget != nil do budget^ -= len(raw)
	return mime, enc, true
}

// Appends ACP v1 audio content blocks (`,"type":"audio","data":...,"mimeType":...`) from a
// newline-separated list of `.wav`/`.m4a` paths. Assumes a leading block was already written.
prompt_audio_write_acp_nl :: proc(sb: ^strings.Builder, audio_nl: string, budget: ^int) -> int {
	count := 0
	rest := audio_nl
	for p in strings.split_lines_iterator(&rest) {
		mime, b64, ok := prompt_audio_read_acp_encoded(p, budget, context.allocator)
		if !ok do continue
		strings.write_string(sb, `,{"type":"audio","data":"`)
		strings.write_string(sb, b64)
		strings.write_string(sb, `","mimeType":"`)
		strings.write_string(sb, mime)
		strings.write_string(sb, `"}`)
		delete(b64)
		count += 1
	}
	return count
}

// Appends Codex `{"type":"localAudio","path":"..."}` input items from a newline-separated list
// of audio paths if EVERY valid clip and the combined turn fit Codex's 50 MiB encoded and
// 64 MiB decoded budgets. Falls back cleanly (writes 0 items) when oversized.
prompt_audio_write_codex_nl :: proc(sb: ^strings.Builder, audio_nl: string) -> int {
	if len(audio_nl) == 0 do return 0
	valid_paths := make([dynamic]string, 0, 4, context.temp_allocator)
	total_raw: i64 = 0
	total_decoded: i64 = 0
	oversized := false

	rest := audio_nl
	for p in strings.split_lines_iterator(&rest) {
		if len(p) == 0 || !attachment_is_codex_audio(p) do continue
		sz, dec, ok := audio_validate_codex_file(p)
		if !ok do continue
		if sz > PROMPT_CODEX_AUDIO_FILE_BUDGET {
			oversized = true
			break
		}
		total_raw += sz
		total_decoded += dec
		// Encoded data-URL bytes: 4 * ceil(sz / 3) + 24
		encoded_total := 4 * ((total_raw + 2) / 3) + 24 * i64(len(valid_paths) + 1)
		if encoded_total > PROMPT_CODEX_AUDIO_ENCODED_BUDGET || total_decoded > PROMPT_CODEX_AUDIO_DECODED_BUDGET {
			oversized = true
			break
		}
		append(&valid_paths, p)
	}
	if oversized || len(valid_paths) == 0 do return 0
	for p in valid_paths {
		strings.write_string(sb, `,{"type":"localAudio","path":`)
		json_write_str(sb, p)
		strings.write_byte(sb, '}')
	}
	return len(valid_paths)
}
