package diri

import "../sysport/posix"
import "base:runtime"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
mm_test_dir :: proc(name: string) -> string {
	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-mm-%s-%d-%d", base, name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	return dir
}

// Builds a minimal valid uncompressed PDF with `n_pages` visible `/Type /Page` objects.
@(private = "file")
mm_make_pdf :: proc(n_pages: int, extra_token := "", allocator := context.temp_allocator) -> []u8 {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
	fmt.sbprintf(&sb, "2 0 obj\n<< /Type /Pages /Count %d /Kids [", n_pages)
	for i in 0 ..< n_pages {
		if i > 0 do strings.write_byte(&sb, ' ')
		fmt.sbprintf(&sb, "%d 0 R", 3 + i)
	}
	strings.write_string(&sb, "] >>\nendobj\n")
	for i in 0 ..< n_pages {
		fmt.sbprintf(&sb, "%d 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] %s>>\nendobj\n", 3 + i, i == 0 ? extra_token : "")
	}
	strings.write_string(&sb, "trailer\n<< /Root 1 0 R >>\n%%EOF\n")
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
mm_make_png :: proc() -> []u8 {
	@(static) data := [?]u8{
		0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
		0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R',
		0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
		0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE,
	}
	return data[:]
}

@(private = "file")
mm_make_jpeg :: proc() -> []u8 {
	@(static) data := [?]u8{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0xFF, 0xD9}
	return data[:]
}

// Builds a minimal valid 16-bit mono PCM WAV file.
@(private = "file")
mm_make_wav :: proc(sample_rate: u32, num_samples: int, allocator := context.temp_allocator) -> []u8 {
	data_bytes := u32(num_samples * 2)
	buf := make([]u8, 44 + int(data_bytes), allocator)
	copy(buf[0:4], "RIFF")
	_ = endian.put_u32(buf[4:8], .Little, 36 + data_bytes)
	copy(buf[8:12], "WAVE")
	copy(buf[12:16], "fmt ")
	_ = endian.put_u32(buf[16:20], .Little, 16) // PCM fmt chunk size
	_ = endian.put_u16(buf[20:22], .Little, 1)  // PCM format
	_ = endian.put_u16(buf[22:24], .Little, 1)  // mono
	_ = endian.put_u32(buf[24:28], .Little, sample_rate)
	_ = endian.put_u32(buf[28:32], .Little, sample_rate * 2) // byteRate
	_ = endian.put_u16(buf[32:34], .Little, 2)               // blockAlign
	_ = endian.put_u16(buf[34:36], .Little, 16)              // bitsPerSample
	copy(buf[36:40], "data")
	_ = endian.put_u32(buf[40:44], .Little, data_bytes)
	return buf
}

// Builds a minimal ISO BMFF container with `ftyp` + `moov > trak > mdia > hdlr(<handler>)`.
@(private = "file")
mm_make_mp4 :: proc(handler: string, allocator := context.temp_allocator) -> []u8 {
	// hdlr box: 8 header + 4 version/flags + 4 pre_defined + 4 handler_type = 20 bytes
	hdlr := make([dynamic]u8, 0, 20, context.temp_allocator)
	append(&hdlr, 0, 0, 0, 20, 'h', 'd', 'l', 'r', 0, 0, 0, 0, 0, 0, 0, 0)
	append(&hdlr, ..transmute([]u8)handler)

	wrap :: proc(typ: string, body: []u8) -> [dynamic]u8 {
		out := make([dynamic]u8, 8 + len(body), context.temp_allocator)
		_ = endian.put_u32(out[0:4], .Big, u32(8 + len(body)))
		copy(out[4:8], typ)
		copy(out[8:], body)
		return out
	}
	mdia := wrap("mdia", hdlr[:])
	trak := wrap("trak", mdia[:])
	moov := wrap("moov", trak[:])
	ftyp := wrap("ftyp", transmute([]u8)string("M4A \x00\x00\x00\x00M4A isom"))
	out := make([]u8, len(ftyp) + len(moov), allocator)
	copy(out[0:len(ftyp)], ftyp[:])
	copy(out[len(ftyp):], moov[:])
	return out
}

// Builds a minimal Stored (method 0) ZIP archive from `(name, content)` pairs.
@(private = "file")
mm_zip_entry :: struct {
	name:           string,
	content:        string,
	fake_uncomp_sz: u32, // 0 = use len(content); non-zero simulates a zip-bomb declared size
}

@(private = "file")
mm_make_zip :: proc(files: []mm_zip_entry, allocator := context.temp_allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 1024, allocator)
	offsets := make([]u32, len(files), context.temp_allocator)

	put16 :: proc(b: ^[dynamic]u8, v: u16) {
		tmp: [2]u8
		_ = endian.put_u16(tmp[:], .Little, v)
		append(b, ..tmp[:])
	}
	put32 :: proc(b: ^[dynamic]u8, v: u32) {
		tmp: [4]u8
		_ = endian.put_u32(tmp[:], .Little, v)
		append(b, ..tmp[:])
	}

	// Local file headers + stored payloads
	for f, i in files {
		offsets[i] = u32(len(buf))
		comp_sz := u32(len(f.content))
		uncomp_sz := f.fake_uncomp_sz > 0 ? f.fake_uncomp_sz : comp_sz
		put32(&buf, 0x04034b50)
		put16(&buf, 20) // version needed
		put16(&buf, 0)  // flags
		put16(&buf, 0)  // method: Stored
		put16(&buf, 0)  // mod time
		put16(&buf, 0)  // mod date
		put32(&buf, 0)  // crc32 (unchecked by reader)
		put32(&buf, comp_sz)
		put32(&buf, uncomp_sz)
		put16(&buf, u16(len(f.name)))
		put16(&buf, 0) // extra len
		append(&buf, ..transmute([]u8)f.name)
		append(&buf, ..transmute([]u8)f.content)
	}

	cd_start := u32(len(buf))
	for f, i in files {
		comp_sz := u32(len(f.content))
		uncomp_sz := f.fake_uncomp_sz > 0 ? f.fake_uncomp_sz : comp_sz
		put32(&buf, 0x02014b50)
		put16(&buf, 20) // version made by
		put16(&buf, 20) // version needed
		put16(&buf, 0)  // flags
		put16(&buf, 0)  // method: Stored
		put16(&buf, 0)  // time
		put16(&buf, 0)  // date
		put32(&buf, 0)  // crc32
		put32(&buf, comp_sz)
		put32(&buf, uncomp_sz)
		put16(&buf, u16(len(f.name)))
		put16(&buf, 0) // extra len
		put16(&buf, 0) // comment len
		put16(&buf, 0) // disk start
		put16(&buf, 0) // int attr
		put32(&buf, 0) // ext attr
		put32(&buf, offsets[i])
		append(&buf, ..transmute([]u8)f.name)
	}
	cd_size := u32(len(buf)) - cd_start

	// EOCD
	put32(&buf, 0x06054b50)
	put16(&buf, 0) // disk
	put16(&buf, 0) // cd disk
	put16(&buf, u16(len(files)))
	put16(&buf, u16(len(files)))
	put32(&buf, cd_size)
	put32(&buf, cd_start)
	put16(&buf, 0) // comment len
	return buf[:]
}

@(private = "file")
mm_read_pipe_lines :: proc(fd: i32) -> []string {
	buf := make([dynamic]u8, 0, 4096, context.temp_allocator)
	tmp: [4096]u8
	for {
		n := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
		if n <= 0 do break
		append(&buf, ..tmp[:n])
	}
	lines := make([dynamic]string, 0, 8, context.temp_allocator)
	rest := string(buf[:])
	for line in strings.split_lines_iterator(&rest) {
		if len(strings.trim_space(line)) > 0 do append(&lines, line)
	}
	return lines[:]
}

// ── 1. Claude native PDFs ────────────────────────────────────────────────────

@(test)
test_claude_pdf_page_estimation_and_inlining :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Valid PDFs
	p1, ok1 := prompt_pdf_estimate_pages(mm_make_pdf(1))
	testing.expect(t, ok1 && p1 == 1, "1-page PDF")
	p3, ok3 := prompt_pdf_estimate_pages(mm_make_pdf(3))
	testing.expect(t, ok3 && p3 == 3, "3-page PDF")
	p101, ok101 := prompt_pdf_estimate_pages(mm_make_pdf(101))
	testing.expect(t, ok101 && p101 == 101, "101-page PDF counts cleanly")

	// Rejected PDFs: non-PDF magic, missing %%EOF, /ObjStm, /XRef, /Encrypt, /Prev, mismatched /Count
	_, bad_magic := prompt_pdf_estimate_pages(transmute([]u8)string("NOTPDF-1.4 %%EOF"))
	testing.expect(t, !bad_magic, "non-%PDF- rejected")
	_, bad_enc := prompt_pdf_estimate_pages(mm_make_pdf(1, "/Encrypt 9 0 R "))
	testing.expect(t, !bad_enc, "encrypted PDF rejected")
	_, bad_objstm := prompt_pdf_estimate_pages(mm_make_pdf(1, "/ObjStm "))
	testing.expect(t, !bad_objstm, "/ObjStm PDF rejected")
	_, bad_prev := prompt_pdf_estimate_pages(mm_make_pdf(1, "/Prev 123 "))
	testing.expect(t, !bad_prev, "incremental /Prev PDF rejected")
	mismatch := transmute([]u8)string("%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n2 0 obj << /Type /Pages /Count 5 /Kids [3 0 R] >> endobj\n3 0 obj << /Type /Page >> endobj\n%%EOF")
	_, bad_count := prompt_pdf_estimate_pages(mismatch)
	testing.expect(t, !bad_count, "mismatched /Count vs /Page rejected")

	// End-to-end Claude user message with PDF + PNG + >100 page PDF + encrypted PDF.
	dir := mm_test_dir("pdf")
	defer os.remove_all(dir)
	good_pdf := fmt.tprintf("%s/spec.pdf", dir)
	big_pdf := fmt.tprintf("%s/huge.pdf", dir)
	enc_pdf := fmt.tprintf("%s/secret.pdf", dir)
	png_path := fmt.tprintf("%s/diagram.png", dir)
	_ = os.write_entire_file(good_pdf, mm_make_pdf(2))
	_ = os.write_entire_file(big_pdf, mm_make_pdf(101))
	_ = os.write_entire_file(enc_pdf, mm_make_pdf(1, "/Encrypt 9 0 R "))
	_ = os.write_entire_file(png_path, mm_make_png())

	wire := ask_claude_user_message("summarize these", "k-pdf", "", {good_pdf, big_pdf, png_path, enc_pdf})
	val, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	if err != .None do return
	content := val.(json.Object)["message"].(json.Object)["content"].(json.Array)
	// Preserves original attachment order: [document(good_pdf), image(png_path), text]
	testing.expect_value(t, len(content), 3)
	if len(content) != 3 do return

	doc := content[0].(json.Object)
	testing.expect_value(t, json_obj_str(doc, "type", ""), "document")
	src := doc["source"].(json.Object)
	testing.expect_value(t, json_obj_str(src, "type", ""), "base64")
	testing.expect_value(t, json_obj_str(src, "media_type", ""), "application/pdf")
	dec, derr := base64.decode(json_obj_str(src, "data", ""), allocator = context.temp_allocator)
	testing.expect(t, derr == nil && string(dec) == string(mm_make_pdf(2)), "PDF bytes round-trip")

	img := content[1].(json.Object)
	testing.expect_value(t, json_obj_str(img, "type", ""), "image")
	txt := content[2].(json.Object)
	testing.expect_value(t, json_obj_str(txt, "type", ""), "text")
	testing.expect_value(t, json_obj_str(txt, "text", ""), "summarize these")

	// Shared budget reserves images before earlier PDFs.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '[')
	budget := 220 // fits tiny PNG (~44 b64 + 128 = 172), not the 2-page PDF (~340 b64 + 128)
	pages_left := PROMPT_PDF_MAX_PAGES
	need_comma := false
	written := prompt_media_write_claude(&sb, {good_pdf, png_path}, &budget, &pages_left, &need_comma)
	strings.write_byte(&sb, ']')
	testing.expect_value(t, written, 1)
	testing.expect(t, strings.contains(strings.to_string(sb), `"type":"image"`), "image wins tight budget over earlier PDF")
}

// ── 2. Claude /skill dispatch + block ordering ───────────────────────────────

@(test)
test_claude_skill_dispatch_and_block_ordering :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := mm_test_dir("skill")
	defer os.remove_all(dir)
	png_path := fmt.tprintf("%s/ui.png", dir)
	pdf_path := fmt.tprintf("%s/doc.pdf", dir)
	_ = os.write_entire_file(png_path, mm_make_png())
	_ = os.write_entire_file(pdf_path, mm_make_pdf(1))

	skills := [?]Claude_Skill_Target{
		{name = "review", path = "/skills/review/SKILL.md"},
		{name = "secret-deploy", path = "/skills/secret-deploy/SKILL.md", user_invocation_only = true},
	}

	// Case 1: `/review` opens the prompt with image + PDF -> [image, document, "/review ..."] (no leadingText).
	{
		wire := ask_claude_user_message("/review check the layout", "", "", {png_path, pdf_path}, skills[:])
		val, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
		testing.expect(t, err == .None)
		content := val.(json.Object)["message"].(json.Object)["content"].(json.Array)
		testing.expect_value(t, len(content), 3)
		if len(content) == 3 {
			testing.expect_value(t, json_obj_str(content[0].(json.Object), "type", ""), "image")
			testing.expect_value(t, json_obj_str(content[1].(json.Object), "type", ""), "document")
			testing.expect_value(t, json_obj_str(content[2].(json.Object), "type", ""), "text")
			testing.expect_value(t, json_obj_str(content[2].(json.Object), "text", ""), "/review check the layout")
		}
	}

	// Case 2: mid-message `/review` with attached image -> [leadingText, image, "/review on auth"].
	{
		prompt := fmt.tprintf("Look at [Image 1] and run /review on auth\n\n[Attached files]\n1. %s", png_path)
		wire := ask_claude_user_message(prompt, "", "", {png_path}, skills[:])
		val, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
		testing.expect(t, err == .None)
		content := val.(json.Object)["message"].(json.Object)["content"].(json.Array)
		testing.expect_value(t, len(content), 3)
		if len(content) == 3 {
			testing.expect_value(t, json_obj_str(content[0].(json.Object), "type", ""), "text")
			testing.expect_value(t, json_obj_str(content[0].(json.Object), "text", ""), prompt)
			testing.expect_value(t, json_obj_str(content[1].(json.Object), "type", ""), "image")
			testing.expect_value(t, json_obj_str(content[2].(json.Object), "type", ""), "text")
			testing.expect(t, strings.has_prefix(json_obj_str(content[2].(json.Object), "text", ""), "/review on auth"), "last block starts with /review")
		}
	}

	// Case 3: earlier user-only skill gets annotated; final skill gets native expansion; trailing punct gets space.
	{
		d, ok := plan_claude_skill_dispatch("first /secret-deploy then /review, please", skills[:])
		testing.expect(t, ok)
		testing.expect(t, strings.contains(d.leading_text, "[The user invoked this skill. Follow the instructions at: /skills/secret-deploy/SKILL.md]"), d.leading_text)
		testing.expect_value(t, d.command_text, "/review , please")
	}

	// Case 4: file paths, `/goal`, and handoff history mentions are NOT split.
	{
		_, ok_path := plan_claude_skill_dispatch("open /review/foo.txt please", skills[:])
		testing.expect(t, !ok_path, "file path starting with /review/ must not match skill")
		_, ok_goal := plan_claude_skill_dispatch("/goal finish with /review", skills[:])
		testing.expect(t, !ok_goal, "/goal must stay a single block")
		handoff := "[Diri mid-thread handoff:]\nUser: /review old\n\nCurrent user message:\njust say hi"
		_, ok_handoff := plan_claude_skill_dispatch(handoff, skills[:])
		testing.expect(t, !ok_handoff, "mentions in handoff history must be ignored")
	}

	// Case 5: frontmatter parses disable-model-invocation: true.
	{
		name, desc, _, user_only, ok := cmd_frontmatter_parse_full("---\nname: deploy\ndescription: Ship it\ndisable-model-invocation: true\n---\nbody")
		testing.expect(t, ok && name == "deploy" && desc == "Ship it" && user_only)
	}
}

// ── 3. Native audio attachments (ACP & Codex) ────────────────────────────────

@(test)
test_prompt_audio_validation_and_acp_codex :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Container / magic-header checks
	wav := mm_make_wav(16_000, 160)
	testing.expect(t, prompt_audio_has_wav_audio(wav), "valid WAV accepted")
	testing.expect(t, !prompt_audio_has_wav_audio(transmute([]u8)string("RIFFxxxxWAVEshort")), "short WAV rejected")

	m4a_ok := mm_make_mp4("soun")
	m4a_vid := mm_make_mp4("vide")
	testing.expect(t, prompt_audio_is_mp4_bytes(m4a_ok), "audio-only MP4 accepted")
	testing.expect(t, !prompt_audio_is_mp4_bytes(m4a_vid), "video MP4 renamed .m4a rejected")

	mp3_bare := [?]u8{0xFF, 0xFB, 0x90, 0x00, 0x00, 0x00}
	testing.expect(t, prompt_audio_is_mp3_bytes(mp3_bare[:]), "valid MP3 frame accepted")
	testing.expect(t, !prompt_audio_is_mp3_bytes(transmute([]u8)string("NOT_AN_MP3")), "garbage MP3 rejected")

	// Valid Ogg Opus (2 pages: BOS OpusHead + non-BOS second page)
	ogg := make([dynamic]u8, 0, 80, context.temp_allocator)
	append(&ogg, 'O', 'g', 'g', 'S', 0, 2)
	for _ in 0 ..< 20 do append(&ogg, 0)
	append(&ogg, 1, 8) // 1 segment of 8 bytes
	append(&ogg, ..transmute([]u8)string("OpusHead"))
	append(&ogg, 'O', 'g', 'g', 'S', 0, 0) // second page, non-BOS
	for _ in 0 ..< 21 do append(&ogg, 0)
	testing.expect(t, prompt_audio_is_ogg_bytes(ogg[:]), "valid Ogg Opus accepted")
	ogg[36 + 5] = 2 // second BOS page -> could be video stream
	testing.expect(t, !prompt_audio_is_ogg_bytes(ogg[:]), "multi-BOS Ogg rejected")

	// Valid WebM audio (EBML header "webm" + Segment(10) + Tracks(5) + TrackEntry(3) + TrackType(1)=2)
	webm := [?]u8{
		0x1A, 0x45, 0xDF, 0xA3, 0x84, 'w', 'e', 'b', 'm',
		0x18, 0x53, 0x80, 0x67, 0x8A,
		0x16, 0x54, 0xAE, 0x6B, 0x85,
		0xAE, 0x83,
		0x83, 0x81, 0x02,
	}
	testing.expect(t, prompt_audio_is_webm_bytes(webm[:]), "audio WebM accepted")
	webm_vid := webm
	webm_vid[len(webm_vid) - 1] = 0x01 // TrackType=1 (video)
	testing.expect(t, !prompt_audio_is_webm_bytes(webm_vid[:]), "video WebM rejected")

	// Write files to scratch dir for ACP & Codex wire tests
	dir := mm_test_dir("audio")
	defer os.remove_all(dir)
	wav_path := fmt.tprintf("%s/voice.wav", dir)
	m4a_path := fmt.tprintf("%s/memo.m4a", dir)
	bad_m4a := fmt.tprintf("%s/video.m4a", dir)
	_ = os.write_entire_file(wav_path, wav)
	_ = os.write_entire_file(m4a_path, m4a_ok)
	_ = os.write_entire_file(bad_m4a, m4a_vid)

	// ACP: agent with promptCapabilities.audio = true receives native audio blocks + handoff preserves can_audio.
	{
		fds: [2]posix.FD
		testing.expect_value(t, posix.pipe(&fds), posix.result.OK)
		defer posix.close(fds[0])
		_ = posix.fcntl(fds[0], .SETFL, posix.fcntl(fds[0], .GETFL) | posix.O_NONBLOCK)
		_ = posix.fcntl(fds[1], .SETFL, posix.fcntl(fds[1], .GETFL) | posix.O_NONBLOCK)

		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-aud"), model_id = strings.clone("gemini-4-neon-high"), cwd = strings.clone("/tmp")})
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-aud"), msg_idx = 0, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(fds[1])})
		defer {
			for &j in d.jobs do daemon_job_destroy(&j)
			delete(d.jobs)
		}

		job := &d.jobs[0]
		acp_job_begin(&d, job, "transcribe", "", "/tmp", .Default, {wav_path, m4a_path, bad_m4a})
		_ = mm_read_pipe_lines(i32(fds[0])) // initialize
		acp_job_line(&d, job, `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true,"audio":true}}}}`)
		testing.expect(t, job.acp.can_audio, "initialize records promptCapabilities.audio")
		_ = mm_read_pipe_lines(i32(fds[0])) // session/new
		acp_job_line(&d, job, `{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-aud"}}`)
		lines := mm_read_pipe_lines(i32(fds[0]))
		testing.expect_value(t, len(lines), 1)
		if len(lines) == 1 {
			v, err := json.parse(transmute([]u8)lines[0], allocator = context.temp_allocator)
			testing.expect(t, err == .None)
			prompt := v.(json.Object)["params"].(json.Object)["prompt"].(json.Array)
			// text + voice.wav + memo.m4a (video.m4a skipped)
			testing.expect_value(t, len(prompt), 3)
			if len(prompt) == 3 {
				a1 := prompt[1].(json.Object)
				a2 := prompt[2].(json.Object)
				testing.expect_value(t, json_obj_str(a1, "type", ""), "audio")
				testing.expect_value(t, json_obj_str(a1, "mimeType", ""), "audio/wav")
				testing.expect_value(t, json_obj_str(a2, "type", ""), "audio")
				testing.expect_value(t, json_obj_str(a2, "mimeType", ""), "audio/mp4")
			}
		}

		// Handoff preserves can_audio and audio.
		hsb := strings.builder_make(context.temp_allocator)
		strings.write_string(&hsb, `{"x":1`)
		acp_handoff_write(&hsb, job)
		strings.write_byte(&hsb, '}')
		hv, herr := json.parse(transmute([]u8)strings.to_string(hsb), allocator = context.temp_allocator)
		testing.expect(t, herr == .None)
		if herr == .None {
			restored: Daemon_Job
			acp_handoff_read(hv.(json.Object), &restored)
			defer acp_run_free(&restored)
			testing.expect(t, restored.acp != nil && restored.acp.can_audio, "handoff preserves can_audio")
			testing.expect(t, strings.contains(restored.acp.audio, wav_path), "handoff preserves audio paths")
		}
	}

	// Codex model catalog: parses input_modalities / inputModalities audio support and round-trips cache.
	{
		cache_json := `{"models":[{"slug":"gpt-audio-test","display_name":"GPT Audio","visibility":"list","input_modalities":["text","image","audio"]},{"slug":"gpt-text-only","display_name":"GPT Text","visibility":"list","input_modalities":["text","image"]}]}`
		entries := make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
		testing.expect(t, models_parse_codex_cache(cache_json, &entries, context.temp_allocator))
		testing.expect_value(t, len(entries), 2)
		testing.expect(t, .Audio in entries[0].supports, "models_cache audio modality detected")
		testing.expect(t, .Audio not_in entries[1].supports, "text+image model does not claim audio")

		rpc_out := "{\"id\":3,\"result\":{\"data\":[{\"model\":\"gpt-audio-rpc\",\"displayName\":\"GPT Audio RPC\",\"inputModalities\":[\"text\",\"audio\"]}]}}\n"
		rpc_entries := make([dynamic]Model_Entry, 0, 2, context.temp_allocator)
		listed, _ := models_parse_codex_appserver(rpc_out, &rpc_entries, context.temp_allocator)
		testing.expect(t, listed && len(rpc_entries) == 1 && .Audio in rpc_entries[0].supports, "app-server model/list audio modality detected")

		// Cache encode/decode round-trip preserves .Audio on Codex models.
		per: [Agent_Provider][dynamic]Model_Entry
		per[.Codex] = entries
		st: [Agent_Provider]Model_Provider_Status
		st[.Codex] = .Ok
		b := model_bank_build(&per, st, 1000, context.temp_allocator)
		enc := models_cache_encode(b, context.temp_allocator)
		b2, ok2 := models_cache_decode(enc, context.temp_allocator)
		testing.expect(t, ok2 && b2 != nil && b2.count == 2 && .Audio in b2.specs[0].supports)
	}

	// Codex wire: emits localAudio only when model supports audio and turn is local.
	{
		per: [Agent_Provider][dynamic]Model_Entry
		per[.Codex] = make([dynamic]Model_Entry, 0, 2, context.temp_allocator)
		append(&per[.Codex], Model_Entry{id = "gpt-audio-1", label = "GPT Audio", short = "GPT Audio", provider = .Codex, listed = true, supports = {.Audio}})
		append(&per[.Codex], Model_Entry{id = "gpt-noaudio-1", label = "GPT Plain", short = "GPT Plain", provider = .Codex, listed = true})
		st: [Agent_Provider]Model_Provider_Status
		st[.Codex] = .Ok
		prev_bank := models_bank_published()
		models_bank_publish(model_bank_build(&per, st, 1000, context.temp_allocator))
		defer models_bank_publish(prev_bank)

		run_case :: proc(t: ^testing.T, model_id, remote_host: string, atts: []string) -> string {
			fds: [2]posix.FD
			testing.expect_value(t, posix.pipe(&fds), posix.result.OK)
			defer posix.close(fds[0])
			_ = posix.fcntl(fds[0], .SETFL, posix.fcntl(fds[0], .GETFL) | posix.O_NONBLOCK)
			_ = posix.fcntl(fds[1], .SETFL, posix.fcntl(fds[1], .GETFL) | posix.O_NONBLOCK)
			d: Daemon
			d.listen_fd = -1
			store_state_init(&d.state)
			defer store_state_destroy(&d.state)
			append(&d.state.threads, Store_Thread{id = strings.clone("t-cx"), model_id = strings.clone(model_id), cwd = strings.clone("/tmp")})
			append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-cx"), msg_idx = 0, provider = .Codex, model_id = strings.clone(model_id), remote_host = strings.clone(remote_host), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(fds[1])})
			defer {
				for &j in d.jobs do daemon_job_destroy(&j)
				delete(d.jobs)
			}
			job := &d.jobs[0]
			codex_server_job_begin(&d, job, model_spec_by_id(model_id), "listen to this", "", "/tmp", atts, .Auto_Edit)
			_ = mm_read_pipe_lines(i32(fds[0])) // initialize
			codex_server_job_line(&d, job, `{"id":1,"result":{"userAgent":"codex"}}`)
			_ = mm_read_pipe_lines(i32(fds[0])) // initialized + skills/list + thread/start
			req_id := job.codex.thread_req_id
			codex_server_job_line(&d, job, fmt.tprintf(`{{"id":%d,"result":{{"thread":{{"id":"thr-1"}},"model":"%s"}}}}`, req_id, model_id))
			lines := mm_read_pipe_lines(i32(fds[0]))
			for l in lines do if strings.contains(l, `"method":"turn/start"`) do return strings.clone(l, context.temp_allocator)
			return ""
		}

		// Local audio-capable model -> includes localAudio for voice.wav and memo.m4a (skips video.m4a).
		w_yes := run_case(t, "gpt-audio-1", "", {wav_path, m4a_path, bad_m4a})
		testing.expect(t, strings.contains(w_yes, `"type":"localAudio"`), w_yes)
		testing.expect(t, strings.contains(w_yes, "voice.wav") && strings.contains(w_yes, "memo.m4a"), w_yes)
		testing.expect(t, !strings.contains(w_yes, "video.m4a"), "video-bearing m4a excluded")

		// Local non-audio model -> no localAudio.
		w_no := run_case(t, "gpt-noaudio-1", "", {wav_path})
		testing.expect(t, len(w_no) > 0 && !strings.contains(w_no, `"type":"localAudio"`), w_no)

		// Remote audio-capable model -> no localAudio (Mac path doesn't exist on remote host).
		w_rem := run_case(t, "gpt-audio-1", "forge", {wav_path})
		testing.expect(t, len(w_rem) > 0 && !strings.contains(w_rem, `"type":"localAudio"`), w_rem)
	}
}

// ── 4. Remote Codex image data-URL fallback ──────────────────────────────────

@(test)
test_codex_remote_image_data_url_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := mm_test_dir("rem-cx")
	defer os.remove_all(dir)
	png_path := fmt.tprintf("%s/screen.png", dir)
	misnamed_jpg := fmt.tprintf("%s/photo.png", dir)
	_ = os.write_entire_file(png_path, mm_make_png())
	_ = os.write_entire_file(misnamed_jpg, mm_make_jpeg())

	run_turn :: proc(t: ^testing.T, remote_host: string, atts: []string) -> json.Array {
		fds: [2]posix.FD
		testing.expect_value(t, posix.pipe(&fds), posix.result.OK)
		defer posix.close(fds[0])
		_ = posix.fcntl(fds[0], .SETFL, posix.fcntl(fds[0], .GETFL) | posix.O_NONBLOCK)
		_ = posix.fcntl(fds[1], .SETFL, posix.fcntl(fds[1], .GETFL) | posix.O_NONBLOCK)
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		defer store_state_destroy(&d.state)
		append(&d.state.threads, Store_Thread{id = strings.clone("t-r"), model_id = strings.clone("gpt-6.2-sol"), cwd = strings.clone("/tmp")})
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-r"), msg_idx = 0, provider = .Codex, model_id = strings.clone("gpt-6.2-sol"), remote_host = strings.clone(remote_host), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(fds[1])})
		defer {
			for &j in d.jobs do daemon_job_destroy(&j)
			delete(d.jobs)
		}
		job := &d.jobs[0]
		codex_server_job_begin(&d, job, model_spec_by_id("gpt-6.2-sol"), "check screenshots", "", "/tmp", atts, .Auto_Edit)
		_ = mm_read_pipe_lines(i32(fds[0]))
		codex_server_job_line(&d, job, `{"id":1,"result":{"userAgent":"codex"}}`)
		_ = mm_read_pipe_lines(i32(fds[0]))
		req_id := job.codex.thread_req_id
		codex_server_job_line(&d, job, fmt.tprintf(`{{"id":%d,"result":{{"thread":{{"id":"thr-r"}},"model":"gpt-6.2-sol"}}}}`, req_id))
		lines := mm_read_pipe_lines(i32(fds[0]))
		for l in lines {
			if !strings.contains(l, `"method":"turn/start"`) do continue
			v, err := json.parse(transmute([]u8)l, allocator = context.temp_allocator)
			testing.expect(t, err == .None)
			return v.(json.Object)["params"].(json.Object)["input"].(json.Array)
		}
		return nil
	}

	// Local Codex turn: uses localImage paths.
	local_in := run_turn(t, "", {png_path})
	testing.expect_value(t, len(local_in), 2)
	if len(local_in) == 2 {
		it := local_in[1].(json.Object)
		testing.expect_value(t, json_obj_str(it, "type", ""), "localImage")
		testing.expect_value(t, json_obj_str(it, "path", ""), png_path)
	}

	// Remote Codex turn (`len(remote_host) > 0`): sends inline `{"type":"image","url":"data:<mime>;base64,..."}`.
	rem_in := run_turn(t, "forge", {png_path, misnamed_jpg})
	testing.expect_value(t, len(rem_in), 3)
	if len(rem_in) == 3 {
		i1 := rem_in[1].(json.Object)
		testing.expect_value(t, json_obj_str(i1, "type", ""), "image")
		u1 := json_obj_str(i1, "url", "")
		testing.expect(t, strings.has_prefix(u1, "data:image/png;base64,"), u1)
		dec1, derr1 := base64.decode(strings.trim_prefix(u1, "data:image/png;base64,"), allocator = context.temp_allocator)
		testing.expect(t, derr1 == nil && string(dec1) == string(mm_make_png()), "remote PNG data URL round-trip")

		i2 := rem_in[2].(json.Object)
		testing.expect_value(t, json_obj_str(i2, "type", ""), "image")
		u2 := json_obj_str(i2, "url", "")
		testing.expect(t, strings.has_prefix(u2, "data:image/jpeg;base64,"), "misnamed JPEG sniffed as image/jpeg")
	}
}

// ── 5. Office document text sidecar extraction ───────────────────────────────

@(test)
test_office_text_extraction_and_sidecar :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := mm_test_dir("office")
	defer os.remove_all(dir)

	// Point HOME to scratch dir so cached sidecars stay completely hermetic.
	old_home, had_home := os.lookup_env("HOME", context.allocator)
	defer {
		if had_home {
			_ = os.set_env("HOME", old_home)
			delete(old_home)
		}
	}
	_ = os.set_env("HOME", dir)

	// 1) .docx: paragraphs, table cells, entities, deleted revision skipped, comments included.
	docx_bytes := mm_make_zip({
		{
			name = "word/document.xml",
			content = `<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>` +
				`<w:p><w:r><w:t>Q4 Revenue &amp; Margin &#x2014; Draft</w:t></w:r></w:p>` +
				`<w:p><w:del><w:r><w:delText>OLD_DELETED</w:delText></w:r></w:del><w:r><w:t>Accepted line</w:t></w:r></w:p>` +
				`<w:tbl><w:tr><w:tc><w:p><w:r><w:t>Metric</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>42%</w:t></w:r></w:p></w:tc></w:tr></w:tbl>` +
				`</w:body></w:document>`,
		},
		{
			name = "word/comments.xml",
			content = `<w:comments><w:comment><w:p><w:r><w:t>Reviewer note</w:t></w:r></w:p></w:comment></w:comments>`,
		},
	})
	docx_text, docx_ok := office_extract_text_bytes(".docx", docx_bytes, context.allocator)
	defer delete(docx_text)
	testing.expect(t, docx_ok, "docx extracts")
	testing.expect(t, strings.contains(docx_text, "Q4 Revenue & Margin — Draft"), docx_text)
	testing.expect(t, strings.contains(docx_text, "Accepted line"), docx_text)
	testing.expect(t, !strings.contains(docx_text, "OLD_DELETED"), "deleted tracked change skipped")
	testing.expect(t, strings.contains(docx_text, "Metric") && strings.contains(docx_text, "42%"), docx_text)
	testing.expect(t, strings.contains(docx_text, "## Comments") && strings.contains(docx_text, "Reviewer note"), docx_text)

	// 2) .xlsx: workbook sheets, sharedStrings, inlineStr, boolean, formula without cached result.
	xlsx_bytes := mm_make_zip({
		{
			name = "xl/workbook.xml",
			content = `<workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Summary" r:id="rId1"/></sheets></workbook>`,
		},
		{
			name = "xl/_rels/workbook.xml.rels",
			content = `<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>`,
		},
		{
			name = "xl/sharedStrings.xml",
			content = `<sst><si><t>Product</t></si><si><t>Units</t></si><si><r><t>Diri</t></r><r><t> Pro</t></r></si></sst>`,
		},
		{
			name = "xl/worksheets/sheet1.xml",
			content = `<worksheet><sheetData>` +
				`<row r="1"><c t="s"><v>0</v></c><c t="s"><v>1</v></c><c t="inlineStr"><is><t>Active</t></is></c></row>` +
				`<row r="2"><c t="s"><v>2</v></c><c><v>99</v></c><c t="b"><v>1</v></c><c><f>SUM(B2:B2)</f></c></row>` +
				`</sheetData></worksheet>`,
		},
	})
	xlsx_text, xlsx_ok := office_extract_text_bytes(".xlsx", xlsx_bytes, context.allocator)
	defer delete(xlsx_text)
	testing.expect(t, xlsx_ok, "xlsx extracts")
	testing.expect(t, strings.contains(xlsx_text, "## Summary"), xlsx_text)
	testing.expect(t, strings.contains(xlsx_text, "Product\tUnits\tActive"), xlsx_text)
	testing.expect(t, strings.contains(xlsx_text, "Diri Pro\t99\tTRUE"), xlsx_text)
	testing.expect(t, strings.contains(xlsx_text, "[Some formulas have no saved result and appear as empty cells.]"), xlsx_text)

	// 3) .pptx: numbered slides sorted numerically + speaker notes.
	pptx_bytes := mm_make_zip({
		{
			name = "ppt/slides/slide2.xml",
			content = `<p:sld><a:p><a:r><a:t>Second slide body</a:t></a:r></a:p></p:sld>`,
		},
		{
			name = "ppt/slides/slide1.xml",
			content = `<p:sld><a:p><a:r><a:t>Launch Roadmap</a:t></a:r></a:p></p:sld>`,
		},
		{
			name = "ppt/slides/_rels/slide1.xml.rels",
			content = `<Relationships><Relationship Id="rId1" Target="../notesSlides/notesSlide1.xml"/></Relationships>`,
		},
		{
			name = "ppt/notesSlides/notesSlide1.xml",
			content = `<p:notes><a:p><a:r><a:t>Mention latency win</a:t></a:r></a:p></p:notes>`,
		},
	})
	pptx_text, pptx_ok := office_extract_text_bytes(".pptx", pptx_bytes, context.allocator)
	defer delete(pptx_text)
	testing.expect(t, pptx_ok, "pptx extracts")
	idx1 := strings.index(pptx_text, "## Slide 1")
	idx2 := strings.index(pptx_text, "## Slide 2")
	testing.expect(t, idx1 >= 0 && idx2 > idx1, "slides sorted numerically")
	testing.expect(t, strings.contains(pptx_text, "Launch Roadmap") && strings.contains(pptx_text, "Mention latency win"), pptx_text)

	// 4) Zip-bomb guard rejects archives whose total expanded size exceeds OFFICE_MAX_EXPANDED_BYTES.
	bomb_bytes := mm_make_zip({
		{name = "word/document.xml", content = "<w:t>boom</w:t>", fake_uncomp_sz = u32(OFFICE_MAX_EXPANDED_BYTES + 1)},
	})
	_, bomb_ok := office_extract_text_bytes(".docx", bomb_bytes, context.allocator)
	testing.expect(t, !bomb_ok, "zip-bomb archive rejected")

	// 5) Cached sidecar + `[Attached files]` annotation + Claude `--add-dir`.
	docx_path := fmt.tprintf("%s/plan.docx", dir)
	_ = os.write_entire_file(docx_path, docx_bytes)
	sidecar1, ok1 := office_text_ensure_sidecar(docx_path, context.temp_allocator)
	testing.expect(t, ok1 && len(sidecar1) > 0 && os.exists(sidecar1), "sidecar created")
	sidecar2, ok2 := office_text_ensure_sidecar(docx_path, context.temp_allocator)
	testing.expect_value(t, sidecar2, sidecar1)
	testing.expect(t, ok2)
	side_bytes, serr := os.read_entire_file(sidecar1, context.allocator)
	defer delete(side_bytes)
	testing.expect(t, serr == nil && strings.contains(string(side_bytes), "Q4 Revenue & Margin — Draft"))

	annotated := prompt_with_attachments("review this", {docx_path})
	want_line := fmt.tprintf("1. %s (text extracted to: %s)", docx_path, sidecar1)
	testing.expect(t, strings.contains(annotated, want_line), annotated)

	argv := build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", "hi", context.temp_allocator, {docx_path}, nil, true)
	has_cache_dir := false
	cache_dir := office_text_cache_dir(context.temp_allocator)
	for i in 0 ..< len(argv) - 1 {
		if argv[i] != nil && string(argv[i]) == "--add-dir" && argv[i + 1] != nil && string(argv[i + 1]) == cache_dir {
			has_cache_dir = true
			break
		}
	}
	testing.expect(t, has_cache_dir, "Claude --add-dir includes extracted Office text cache dir")

	// 6) Deflate-compressed ZIP (method 8) decompresses cleanly via core:compress/deflate.
	// Raw deflate stream for `<w:document><w:body><w:p><w:r><w:t>Deflated Hello</w:t></w:r></w:p></w:body></w:document>`
	// (valid single uncompressed-type RFC 1951 deflate block: BFINAL=1, BTYPE=00, LEN, NLEN, literal bytes).
	{
		xml_src :: "<w:document><w:body><w:p><w:r><w:t>Deflated Hello</w:t></w:r></w:p></w:body></w:document>"
		raw_def := make([dynamic]u8, 0, 5 + len(xml_src), context.temp_allocator)
		append(&raw_def, 0x01) // BFINAL=1, BTYPE=00 (stored deflate block)
		ln := u16(len(xml_src))
		nln := ~ln
		append(&raw_def, u8(ln & 0xff), u8(ln >> 8), u8(nln & 0xff), u8(nln >> 8))
		append(&raw_def, ..transmute([]u8)string(xml_src))

		// Build a 1-entry method-8 ZIP archive
		zbuf := make([dynamic]u8, 0, 256, context.temp_allocator)
		put16 :: proc(b: ^[dynamic]u8, v: u16) {
			tmp: [2]u8
			_ = endian.put_u16(tmp[:], .Little, v)
			append(b, ..tmp[:])
		}
		put32 :: proc(b: ^[dynamic]u8, v: u32) {
			tmp: [4]u8
			_ = endian.put_u32(tmp[:], .Little, v)
			append(b, ..tmp[:])
		}
		ename :: "word/document.xml"
		put32(&zbuf, 0x04034b50); put16(&zbuf, 20); put16(&zbuf, 0); put16(&zbuf, 8)
		put16(&zbuf, 0); put16(&zbuf, 0); put32(&zbuf, 0)
		put32(&zbuf, u32(len(raw_def))); put32(&zbuf, u32(len(xml_src)))
		put16(&zbuf, u16(len(ename))); put16(&zbuf, 0)
		append(&zbuf, ..transmute([]u8)string(ename))
		append(&zbuf, ..raw_def[:])
		cd_off := u32(len(zbuf))
		put32(&zbuf, 0x02014b50); put16(&zbuf, 20); put16(&zbuf, 20); put16(&zbuf, 0); put16(&zbuf, 8)
		put16(&zbuf, 0); put16(&zbuf, 0); put32(&zbuf, 0)
		put32(&zbuf, u32(len(raw_def))); put32(&zbuf, u32(len(xml_src)))
		put16(&zbuf, u16(len(ename))); put16(&zbuf, 0); put16(&zbuf, 0)
		put16(&zbuf, 0); put16(&zbuf, 0); put32(&zbuf, 0); put32(&zbuf, 0)
		append(&zbuf, ..transmute([]u8)string(ename))
		cd_sz := u32(len(zbuf)) - cd_off
		put32(&zbuf, 0x06054b50); put16(&zbuf, 0); put16(&zbuf, 0)
		put16(&zbuf, 1); put16(&zbuf, 1); put32(&zbuf, cd_sz); put32(&zbuf, cd_off); put16(&zbuf, 0)

		def_text, def_ok := office_extract_text_bytes(".docx", zbuf[:], context.allocator)
		defer delete(def_text)
		testing.expect(t, def_ok && def_text == "Deflated Hello", def_text)
	}
}

// ── 6. Headless Metal visual verification (DIRI_MULTIMODAL_PNG=<dir>) ────────

@(test)
test_multimodal_parity_frames :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)

	tmp, _ := os.temp_directory(context.temp_allocator)
	home := fmt.aprintf("%s/diri-mm-ui-%d", strings.trim_right(tmp, "/"), os.get_pid())
	wl_remove_tree(home)
	defer {wl_remove_tree(home); delete(home)}
	wl_mkdir_all(fmt.tprintf("%s/.diri-odin", home))
	png_dir, has_png := os.lookup_env("DIRI_MULTIMODAL_PNG", context.allocator)
	if has_png do wl_mkdir_all(png_dir)
	g_sc.png = has_png ? png_dir : ""
	defer {g_sc.png = ""; if has_png do delete(png_dir)}
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		g_app.beh.overlay_count = 0
		field_clear(&g_app.composer_field)
		composer_clear_attachments(&g_app)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()

	// Create real scratch attachments on disk so composer_add_attachment & icons render live.
	// Heap-allocated because app_frame clears context.temp_allocator every frame.
	pdf_path := fmt.aprintf("%s/architecture-spec.pdf", home)
	wav_path := fmt.aprintf("%s/voice-note.wav", home)
	docx_path := fmt.aprintf("%s/q4-plan.docx", home)
	defer {delete(pdf_path); delete(wav_path); delete(docx_path)}
	_ = os.write_entire_file(pdf_path, mm_make_pdf(2))
	_ = os.write_entire_file(wav_path, mm_make_wav(16_000, 160))
	_ = os.write_entire_file(docx_path, mm_make_zip({{name = "word/document.xml", content = "<w:document><w:body><w:p><w:r><w:t>Q4 Plan</w:t></w:r></w:p></w:body></w:document>"}}))
	testing.expect_value(t, att_icon(wav_path), UI_Icon.Volume_Max)
	testing.expect_value(t, att_icon(pdf_path), UI_Icon.File_06)

	if !sc_reset(t, home) do return
	th := &g_app.client.state.threads[0]
	for &m in th.messages do store_message_destroy(&m)
	clear(&th.messages)

	// Shot 1: Before — Claude had to run a Read tool call on the attached PDF (path-only fallback).
	{
		u := Store_Message{from_user = true, text = strings.clone("What is the retry backoff and timeout in this spec?"), model_id = strings.clone("claude-opus-5-5")}
		append(&u.attachments, strings.clone(pdf_path))
		a := Store_Message{
			model_id           = strings.clone("claude-opus-5-5"),
			text               = strings.clone("The spec sets an exponential retry backoff starting at 250 ms (capped at 4 s) and a 30 s request timeout."),
			worked_secs        = 4,
			steps_expanded     = true,
			steps_user_toggled = true,
		}
		append(&a.steps, strings.clone("Read architecture-spec.pdf"))
		append(&a.step_meta, Step_Meta{kind = .Read, status = .Done})
		append(&th.messages, u, a)
		g_app.dark_mode = true
		sc_settle()
		sc_shot("01-before-claude-pdf-read-step")
	}

	// Shot 2: After — Claude reads the attached PDF natively (zero Read steps), and the composer
	// holds mixed multimodal attachments (PDF, audio with speaker icon, Office .docx) + /review.
	{
		for &m in th.messages do store_message_destroy(&m)
		clear(&th.messages)
		u := Store_Message{from_user = true, text = strings.clone("What is the retry backoff and timeout in this spec?"), model_id = strings.clone("claude-opus-5-5")}
		append(&u.attachments, strings.clone(pdf_path))
		a := Store_Message{
			model_id    = strings.clone("claude-opus-5-5"),
			text        = strings.clone("The spec sets an exponential retry backoff starting at 250 ms (capped at 4 s) and a 30 s request timeout."),
			worked_secs = 2,
		}
		append(&th.messages, u, a)

		composer_clear_attachments(&g_app)
		testing.expect(t, composer_add_attachment(&g_app, pdf_path, false))
		testing.expect(t, composer_add_attachment(&g_app, wav_path, false))
		testing.expect(t, composer_add_attachment(&g_app, docx_path, false))
		draft :: "Check these notes and run /review on the rollout plan"
		field_clear(&g_app.composer_field)
		copy(g_app.composer_field.buf[:len(draft)], draft)
		g_app.composer_field.len = len(draft)
		g_app.composer_field.cursor = len(draft)

		g_app.dark_mode = true
		sc_settle()
		sc_shot("02-after-claude-pdf-native-dark")

		g_app.dark_mode = false
		sc_settle()
		sc_shot("03-after-claude-pdf-native-light")
		g_app.dark_mode = true
	}
}
