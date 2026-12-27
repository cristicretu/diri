package diri

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
ho_test_dir :: proc(name: string) -> string {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	dir := fmt.tprintf("%s/diri-ho-%s-%d-%d", tmp, name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
ho_sample_png :: proc() -> []u8 {
	@(static) data := [?]u8{
		0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
		0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R',
		0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
		0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE,
	}
	return data[:]
}

@(private = "file")
ho_sample_jpeg :: proc() -> []u8 {
	@(static) data := [?]u8{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0xFF, 0xD9}
	return data[:]
}

@(private = "file")
ho_sample_webp :: proc() -> []u8 {
	@(static) data := [?]u8{'R', 'I', 'F', 'F', 0x10, 0x00, 0x00, 0x00, 'W', 'E', 'B', 'P', 'V', 'P', '8', ' '}
	return data[:]
}

@(private = "file")
ho_make_pdf :: proc(page_count: int, extra := "") -> []u8 {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n")
	fmt.sbprintf(&sb, "2 0 obj << /Type /Pages /Count %d /Kids [", page_count)
	for i in 0 ..< page_count do fmt.sbprintf(&sb, "%d 0 R ", i + 3)
	strings.write_string(&sb, "] >> endobj\n")
	for i in 0 ..< page_count {
		fmt.sbprintf(&sb, "%d 0 obj << /Type /Page /Parent 2 0 R %s>> endobj\n", i + 3, extra)
	}
	strings.write_string(&sb, "%%EOF\n")
	return transmute([]u8)strings.to_string(sb)
}

// Writes a real, valid, decodable RGBA PNG (stored zlib stream, zero external deps) for visual
// screenshot thumbnails so attachment previews in headless Metal renders look crisp and real.
@(private = "file")
ho_make_ui_mockup_png :: proc(w, h: int, allocator := context.temp_allocator) -> []u8 {
	put_be32 :: proc(b: ^[dynamic]u8, v: u32) {
		append(b, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
	}
	add_chunk :: proc(b: ^[dynamic]u8, tag: string, payload: []u8) {
		put_be32(b, u32(len(payload)))
		start := len(b)
		append(b, ..transmute([]u8)tag)
		append(b, ..payload)
		crc := hash.crc32(b[start:])
		put_be32(b, crc)
	}

	// Build raw RGBA scanlines with filter byte 0 per row.
	stride := 1 + w * 4
	raw := make([dynamic]u8, 0, h * stride, context.temp_allocator)
	for y in 0 ..< h {
		append(&raw, 0) // filter = None
		for x in 0 ..< w {
			r, g, bl: u8 = 26, 28, 34
			if y < 24 {
				// Top bar
				r, g, bl = 36, 39, 48
				if y >= 8 && y <= 15 && x >= 12 && x <= 19 { r, g, bl = 235, 95, 87 }
				else if y >= 8 && y <= 15 && x >= 26 && x <= 33 { r, g, bl = 242, 189, 76 }
				else if y >= 8 && y <= 15 && x >= 40 && x <= 47 { r, g, bl = 98, 197, 84 }
			} else if x < 54 {
				// Sidebar column
				r, g, bl = 31, 34, 42
				if (y >= 36 && y <= 44 || y >= 54 && y <= 62 || y >= 72 && y <= 80) && x >= 10 && x <= 42 {
					r, g, bl = 66, 72, 88
				}
			} else {
				// Main card with a subtle misaligned primary button
				if x >= 70 && x <= w - 16 && y >= 38 && y <= h - 18 {
					r, g, bl = 38, 42, 52
					if x >= 84 && x <= 174 && y >= 52 && y <= 62 { r, g, bl = 185, 194, 214 }
					if x >= 84 && x <= 204 && y >= 72 && y <= 80 { r, g, bl = 112, 120, 140 }
					if x >= 118 && x <= 198 && y >= 96 && y <= 116 { r, g, bl = 78, 134, 245 }
				}
			}
			append(&raw, r, g, bl, 255)
		}
	}

	// Zlib wrapper with stored deflate blocks (max 65535 bytes per block).
	z := make([dynamic]u8, 0, len(raw) + 64, context.temp_allocator)
	append(&z, 0x78, 0x01) // CMF/FLG (no compression)
	off := 0
	for off < len(raw) {
		chunk := min(65535, len(raw) - off)
		final_b: u8 = (off + chunk >= len(raw)) ? 0x01 : 0x00
		append(&z, final_b)
		ln := u16(chunk)
		nln := ~ln
		append(&z, u8(ln & 0xff), u8(ln >> 8), u8(nln & 0xff), u8(nln >> 8))
		append(&z, ..raw[off:off + chunk])
		off += chunk
	}
	put_be32(&z, hash.adler32(raw[:]))

	out := make([dynamic]u8, 0, len(z) + 128, allocator)
	append(&out, 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A)
	ihdr := make([dynamic]u8, 0, 13, context.temp_allocator)
	put_be32(&ihdr, u32(w))
	put_be32(&ihdr, u32(h))
	append(&ihdr, 8, 6, 0, 0, 0) // 8-bit RGBA
	add_chunk(&out, "IHDR", ihdr[:])
	add_chunk(&out, "IDAT", z[:])
	add_chunk(&out, "IEND", nil)
	return out[:]
}

// ── 1. Dynamic window-aware handoff budget ───────────────────────────────────

@(test)
test_handoff_window_budget_scaling :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Target model context window resolution across providers and size tags.
	testing.expect_value(t, handoff_model_context_window(nil, .Acp, "acp:ollama/qwen-16k"), i64(16_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Acp, "acp:ollama/qwen-32k"), i64(32_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Acp, "acp:ollama/llama-64k"), i64(64_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Acp, "acp:opencode/deepseek-v3"), i64(128_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Claude, "claude-opus-4-5"), i64(200_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Claude, "claude-opus-4-6[1m]"), i64(1_000_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Claude, "claude-opus-4-5", auto_compact = 100_000), i64(100_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Codex, "gpt-5.3-codex"), i64(258_400))
	testing.expect_value(t, handoff_model_context_window(nil, .Codex, "gpt-5.4"), i64(400_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Gemini, "gemini-4-neon-high"), i64(1_000_000))
	testing.expect_value(t, handoff_model_context_window(nil, .Grok, "grok-4.5"), i64(256_000))

	// Budget scales smoothly with target window up to 64 KiB (HANDOFF_MAX_BYTES).
	b16 := handoff_compute_budget({window_tokens = 16_000, user_prompt_bytes = 100})
	b32 := handoff_compute_budget({window_tokens = 32_000, user_prompt_bytes = 100})
	b64 := handoff_compute_budget({window_tokens = 64_000, user_prompt_bytes = 100})
	b128 := handoff_compute_budget({window_tokens = 128_000, user_prompt_bytes = 100})
	b200 := handoff_compute_budget({window_tokens = 200_000, user_prompt_bytes = 100})
	b1m := handoff_compute_budget({window_tokens = 1_000_000, user_prompt_bytes = 100})

	testing.expect_value(t, b16, 7_900)
	testing.expect_value(t, b32, 15_900)
	testing.expect_value(t, b64, 47_900)
	testing.expect_value(t, b128, HANDOFF_MAX_BYTES)
	testing.expect_value(t, b200, HANDOFF_MAX_BYTES)
	testing.expect_value(t, b1m, HANDOFF_MAX_BYTES)
	testing.expect(t, b16 < b32 && b32 < b64 && b64 < b128)

	// Round-trip provider switch (Claude -> Gemini -> Claude) subtracts Claude's prior native
	// usage even after Gemini overwrote `th.ctx_used_tokens`.
	th := Store_Thread{
		id            = strings.clone("t-rt"),
		last_provider = .Gemini,
		claude_sid    = strings.clone("cl-1"),
		gemini_sid    = strings.clone("gm-1"),
		ctx_used_tokens   = 12_000,
		ctx_window_tokens = 1_000_000,
		ctx_model         = strings.clone("gemini-4-neon-high"),
	}
	defer store_thread_destroy(&th)
	thread_record_provider_ctx(&th, .Claude, 150_000, 200_000)
	thread_record_provider_ctx(&th, .Gemini, 12_000, 1_000_000)
	append(&th.messages,
		Store_Message{from_user = true, text = strings.clone("earlier claude q")},
		Store_Message{model_id = strings.clone("claude-opus-4-5"), text = strings.clone("earlier claude a")},
		Store_Message{from_user = true, text = strings.clone("gemini q")},
		Store_Message{model_id = strings.clone("gemini-4-neon-high"), text = strings.clone("gemini a")},
	)

	back := handoff_build(&th, .Claude, "continue", context.temp_allocator, nil, -1, "claude-opus-4-5")
	testing.expect(t, back.is_handoff)
	testing.expect_value(t, back.window_tokens, i64(200_000))
	testing.expect_value(t, back.native_used, i64(150_000))
	// 200_000 - 150_000 (native) - 16_000 (work reserve) - len("continue") = 33_992
	testing.expect_value(t, back.budget_bytes, 33_992)

	// Nearly full native session clamps budget cleanly to 0 without overflowing.
	thread_record_provider_ctx(&th, .Claude, 188_000, 200_000)
	full := handoff_build(&th, .Claude, "continue", context.temp_allocator, nil, -1, "claude-opus-4-5")
	testing.expect_value(t, full.budget_bytes, 0)
	testing.expect_value(t, full.omitted_count, 2)
	testing.expect(t, strings.contains(full.prompt, "target context nearly full"), full.prompt)
}

// ── 2. Attachment token allowance (~8k image, ~4k file) ──────────────────────

@(test)
test_handoff_attachment_token_allowance :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect_value(t, handoff_attachment_token_allowance(nil), i64(0))
	testing.expect_value(t, handoff_attachment_token_allowance({"/tmp/a.png"}), HANDOFF_IMAGE_TOKENS)
	testing.expect_value(t, handoff_attachment_token_allowance({"/tmp/spec.pdf"}), HANDOFF_FILE_TOKENS)
	testing.expect_value(
		t,
		handoff_attachment_token_allowance({"/tmp/a.png", "/tmp/b.webp", "/tmp/spec.pdf", "/tmp/notes.txt"}),
		2 * HANDOFF_IMAGE_TOKENS + 2 * HANDOFF_FILE_TOKENS,
	)

	// Subtracting attachment allowance reduces handoff text budget proportionally on tighter windows.
	atts := [?]string{"/tmp/1.png", "/tmp/2.png", "/tmp/3.pdf", "/tmp/4.docx"}
	att_toks := handoff_attachment_token_allowance(atts[:]) // 24,576
	b_no_att := handoff_compute_budget({window_tokens = 64_000, user_prompt_bytes = 100})
	b_with_att := handoff_compute_budget({window_tokens = 64_000, user_prompt_bytes = 100, attachment_tokens = att_toks})
	testing.expect_value(t, b_no_att - b_with_att, int(att_toks))
	testing.expect_value(t, b_with_att, 64_000 - 16_000 - 100 - int(att_toks))

	// On a 1M window, 24.5k attachment tokens still leaves room for the full 64 KiB cap.
	b_large := handoff_compute_budget({window_tokens = 1_000_000, user_prompt_bytes = 100, attachment_tokens = att_toks})
	testing.expect_value(t, b_large, HANDOFF_MAX_BYTES)
}

// ── 3. Exact omitted-turn recovery hints ─────────────────────────────────────

@(test)
test_handoff_omitted_turn_recovery_hints :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Multi-turn omission on a local thread emits exact 0-based index range + diri_read_session call.
	th := Store_Thread{
		id            = strings.clone("t-rec"),
		last_provider = .Claude,
		claude_sid    = strings.clone("cl-1"),
	}
	defer store_thread_destroy(&th)
	body := strings.repeat("a", 6_000, context.temp_allocator)
	for i in 0 ..< 16 {
		append(&th.messages, Store_Message{
			from_user = i % 2 == 0,
			model_id  = strings.clone("claude-opus-4-5"),
			text      = strings.clone(fmt.tprintf("msg-%d %s", i, body)),
		})
	}
	plan := handoff_build(&th, .Acp, "next", context.temp_allocator, nil, -1, "acp:ollama/qwen-32k")
	testing.expect(t, plan.omitted_count > 1, "32k window omits earlier long turns")
	testing.expect_value(t, plan.omitted_first, 0)
	testing.expect_value(t, plan.omitted_last, plan.omitted_count - 1)
	want_hint := fmt.tprintf(
		`[%d earlier messages omitted (indices 0–%d). Included messages below need no read; fetch omitted turns only if needed via diri_read_session(session_id="t-rec", from_index=0, to_index=%d).]`,
		plan.omitted_count, plan.omitted_last, plan.omitted_last,
	)
	testing.expect(t, strings.contains(plan.prompt, want_hint), plan.prompt)

	// Single omitted turn uses singular grammar and exact index.
	// With budget 4_200 (new_cap = 2_048), messages 15 and 14 fit (~2,070 B each) and 13 is omitted.
	sb := strings.builder_make(context.temp_allocator)
	st: Handoff_Write_Stats
	handoff_write_turns(&sb, &th, 13, 16, 4_200, &st)
	single := strings.to_string(sb)
	testing.expect_value(t, st.omitted_count, 1)
	testing.expect_value(t, st.omitted_first, 13)
	testing.expect_value(t, st.omitted_last, 13)
	testing.expect(t, strings.contains(single, `[1 earlier message omitted (index 13). Included messages below need no read; fetch omitted turns only if needed via diri_read_session(session_id="t-rec", from_index=13, to_index=13).]`), single)

	// Remote threads emit the exact index range without suggesting local diri_read_session.
	th.host = strings.clone("devbox")
	rem := handoff_build(&th, .Acp, "next", context.temp_allocator, nil, -1, "acp:ollama/qwen-32k")
	testing.expect(t, strings.contains(rem.prompt, fmt.tprintf("[%d earlier messages omitted (indices 0–%d).]", rem.omitted_count, rem.omitted_last)), rem.prompt)
	testing.expect(t, !strings.contains(rem.prompt, "diri_read_session"), "remote thread must not suggest local diri_read_session")
}

// ── 4. End-to-end diri_read_session(from_index, to_index) MCP recovery ───────

@(private = "file")
Ho_Fake_Daemon :: struct {
	state: Store_State,
	lfd:   i32,
	stop:  bool,
}

@(private = "file")
ho_fake_serve :: proc(f: ^Ho_Fake_Daemon) {
	context.allocator = runtime.default_allocator()
	for !sync.atomic_load(&f.stop) {
		fd := diri_uds_accept(f.lfd)
		if fd < 0 {
			time.sleep(time.Millisecond)
			continue
		}
		rx: [dynamic]u8
		for !sync.atomic_load(&f.stop) {
			line, ok := mcp_uds_read_line(fd, &rx, 1000, context.temp_allocator)
			if !ok do break
			v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
			obj, _ := v.(json.Object)
			if json_obj_str(obj, "op", "") == "get_state" {
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, `{"ev":"state","state":`)
				p := State_Part{last = json_obj_int(obj, "last", 0), reply = json_obj_bool(obj, "reply", false)}
				ids := make([dynamic]string, context.temp_allocator)
				if arr, some := obj["only"].(json.Array); some {
					p.some = true
					for id in arr do append(&ids, string(id.(json.String) or_else ""))
				}
				p.only = ids[:]
				tail := State_Tail{part = &p}
				store_state_write_json(&sb, &f.state, true, for_clients = true, tail = &tail)
				strings.write_byte(&sb, '}')
				_ = daemon_send_line(fd, strings.to_string(sb))
			}
		}
		delete(rx)
		diri_fd_close(fd)
		free_all(context.temp_allocator)
	}
}

@(test)
test_handoff_read_session_index_range :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	base := os.get_env("TMPDIR", context.temp_allocator)
	if len(base) == 0 do base = "/tmp"
	sock := fmt.tprintf("%s/diri-ho-range-%d.sock", strings.trim_right(base, "/"), diri_getpid())
	os.remove(sock)

	f := new(Ho_Fake_Daemon)
	store_state_init(&f.state)
	th := Store_Thread{id = strings.clone("t-range"), title = strings.clone("Range test"), model_id = strings.clone("claude-opus-4-5")}
	for i in 0 ..< 12 {
		append(&th.messages, Store_Message{
			from_user = i % 2 == 0,
			model_id  = strings.clone("claude-opus-4-5"),
			text      = strings.clone(fmt.tprintf("turn-text-%d", i)),
		})
	}
	append(&f.state.threads, th)
	f.lfd = diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
	if !testing.expect(t, f.lfd >= 0, "fake daemon listens") {
		store_state_destroy(&f.state)
		free(f)
		return
	}
	srv_th := thread.create_and_start_with_poly_data(f, ho_fake_serve, init_context = runtime.default_context())
	defer {
		sync.atomic_store(&f.stop, true)
		thread.join(srv_th)
		thread.destroy(srv_th)
		diri_fd_close(f.lfd)
		os.remove(sock)
		store_state_destroy(&f.state)
		free(f)
	}

	srv := Mcp_Server{sock_path = sock, caller_session_id = "t-range"}
	resp, _ := mcp_handle_jsonrpc_line(
		&srv,
		`{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"diri_read_session","arguments":{"session_id":"t-range","from_index":2,"to_index":5}}}`,
		context.temp_allocator,
	)
	v, perr := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	testing.expect(t, perr == .None, resp)
	if perr != .None do return
	res := v.(json.Object)["result"].(json.Object)
	payload_str := json_obj_str(res["content"].(json.Array)[0].(json.Object), "text", "")
	pv, perr2 := json.parse(transmute([]u8)payload_str, allocator = context.temp_allocator)
	testing.expect(t, perr2 == .None, payload_str)
	if perr2 != .None do return
	po := pv.(json.Object)
	testing.expect_value(t, json_obj_int(po, "total_messages", 0), 12)
	msgs := po["messages"].(json.Array)
	testing.expect_value(t, len(msgs), 4)
	if len(msgs) == 4 {
		for k in 0 ..< 4 {
			mo := msgs[k].(json.Object)
			testing.expect_value(t, json_obj_int(mo, "index", -1), k + 2)
			testing.expect_value(t, json_obj_str(mo, "text", ""), fmt.tprintf("turn-text-%d", k + 2))
		}
	}
}

// ── 5. Cross-provider native image & PDF carryover ───────────────────────────

@(test)
test_handoff_cross_provider_native_media_carryover :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ho_test_dir("carry")
	defer os.remove_all(dir)

	png_path := fmt.tprintf("%s/ui-bug.png", dir)
	jpg_path := fmt.tprintf("%s/console.jpg", dir)
	webp_path := fmt.tprintf("%s/diff.webp", dir)
	pdf_path := fmt.tprintf("%s/spec.pdf", dir)
	txt_path := fmt.tprintf("%s/notes.txt", dir)

	_ = os.write_entire_file(png_path, ho_sample_png())
	_ = os.write_entire_file(jpg_path, ho_sample_jpeg())
	_ = os.write_entire_file(webp_path, ho_sample_webp())
	_ = os.write_entire_file(pdf_path, ho_make_pdf(2))
	_ = os.write_entire_file(txt_path, "plain notes")

	// A) Gemini -> Claude: carries still-existing PNG + PDF natively into Claude stream-json blocks.
	{
		th := Store_Thread{id = strings.clone("t-g2c"), last_provider = .Gemini, gemini_sid = strings.clone("gm-1")}
		defer store_thread_destroy(&th)
		u := Store_Message{from_user = true, text = strings.clone("Look at [Image 1] and [File 2]")}
		append(&u.attachments, strings.clone(png_path), strings.clone(pdf_path), strings.clone(txt_path))
		a := Store_Message{model_id = strings.clone("gemini-4-neon-high"), text = strings.clone("The button looks shifted right.")}
		append(&th.messages, u, a)

		plan := handoff_build(&th, .Claude, "Fix the button padding now", context.temp_allocator, nil, -1, "claude-opus-5-5")
		testing.expect(t, plan.is_handoff)
		testing.expect_value(t, len(plan.carried_media), 2)
		testing.expect_value(t, plan.carried_media[0], png_path)
		testing.expect_value(t, plan.carried_media[1], pdf_path)
		testing.expect_value(t, len(plan.native_atts), 2)
		testing.expect(t, strings.contains(plan.prompt, "Carried 2 recent attachments natively"), plan.prompt)
		testing.expect_value(t, plan.attachment_toks, HANDOFF_IMAGE_TOKENS + HANDOFF_FILE_TOKENS)

		// Verify Claude wire JSON embeds both image + PDF document blocks natively before text.
		wire := ask_claude_user_message(plan.prompt, "k-1", "", plan.native_atts)
		v, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
		testing.expect(t, err == .None, wire)
		if err == .None {
			content := v.(json.Object)["message"].(json.Object)["content"].(json.Array)
			testing.expect_value(t, len(content), 3)
			if len(content) == 3 {
				testing.expect_value(t, json_obj_str(content[0].(json.Object), "type", ""), "image")
				testing.expect_value(t, json_obj_str(content[0].(json.Object)["source"].(json.Object), "media_type", ""), "image/png")
				testing.expect_value(t, json_obj_str(content[1].(json.Object), "type", ""), "document")
				testing.expect_value(t, json_obj_str(content[1].(json.Object)["source"].(json.Object), "media_type", ""), "application/pdf")
				testing.expect_value(t, json_obj_str(content[2].(json.Object), "type", ""), "text")
			}
		}

		// Same-provider Gemini resume carries nothing extra.
		same := handoff_build(&th, .Gemini, "keep going", context.temp_allocator, nil, -1, "gemini-4-neon-high")
		testing.expect(t, !same.is_handoff)
		testing.expect_value(t, len(same.carried_media), 0)
		testing.expect_value(t, len(same.native_atts), 0)
	}

	// B) Claude -> Codex (local & remote): carries images natively, skips PDF (stays in [Attached files]).
	{
		th := Store_Thread{id = strings.clone("t-c2x"), last_provider = .Claude, claude_sid = strings.clone("cl-1")}
		defer store_thread_destroy(&th)
		u := Store_Message{from_user = true, text = strings.clone("Inspect [Image 1] and [File 2]")}
		append(&u.attachments, strings.clone(png_path), strings.clone(pdf_path))
		a := Store_Message{model_id = strings.clone("claude-opus-5-5"), text = strings.clone("Confirmed.")}
		append(&th.messages, u, a)

		plan := handoff_build(&th, .Codex, "Write a fix", context.temp_allocator, nil, -1, "gpt-5.3-codex")
		testing.expect_value(t, len(plan.carried_media), 1)
		testing.expect_value(t, plan.carried_media[0], png_path)
		testing.expect(t, strings.contains(plan.prompt, pdf_path), "PDF still listed in [Attached files]")

		// Local Codex receives the carried PNG path.
		local_imgs := codex_server_images(plan.native_atts)
		defer delete(local_imgs)
		testing.expect_value(t, local_imgs, png_path)

		// Remote Codex encodes it as a data:image/png;base64,... URL item.
		rsb := strings.builder_make(context.temp_allocator)
		strings.write_string(&rsb, `[{"type":"text","text":"x"}`)
		budget := PROMPT_IMAGE_MAX_B64_BYTES
		n_rem := prompt_images_write_codex_data_urls_nl(&rsb, prompt_image_paths_nl(plan.native_atts, context.temp_allocator), &budget)
		strings.write_byte(&rsb, ']')
		testing.expect_value(t, n_rem, 1)
		testing.expect(t, strings.contains(strings.to_string(rsb), `"url":"data:image/png;base64,`), strings.to_string(rsb))
	}

	// C) Codex -> Gemini (ACP): carries WebP + PNG natively into ACP prompt blocks.
	{
		th := Store_Thread{id = strings.clone("t-x2g"), last_provider = .Codex, codex_sid = strings.clone("cx-1")}
		defer store_thread_destroy(&th)
		u := Store_Message{from_user = true, text = strings.clone("Compare [Image 1]")}
		append(&u.attachments, strings.clone(webp_path))
		a := Store_Message{model_id = strings.clone("gpt-5.3-codex"), text = strings.clone("Checked.")}
		append(&th.messages, u, a)

		// Current turn attaches jpg_path; it stays first, carried webp_path follows.
		plan := handoff_build(&th, .Gemini, "Compare against [Image 1]", context.temp_allocator, {jpg_path}, -1, "gemini-4-neon-high")
		testing.expect_value(t, len(plan.carried_media), 1)
		testing.expect_value(t, plan.carried_media[0], webp_path)
		testing.expect_value(t, len(plan.native_atts), 2)
		testing.expect_value(t, plan.native_atts[0], jpg_path)
		testing.expect_value(t, plan.native_atts[1], webp_path)

		asb := strings.builder_make(context.temp_allocator)
		strings.write_string(&asb, `[{"type":"text","text":"x"}`)
		budget := PROMPT_IMAGE_MAX_B64_BYTES
		n_acp := prompt_images_write_acp(&asb, plan.native_atts, &budget)
		strings.write_byte(&asb, ']')
		testing.expect_value(t, n_acp, 2)
		av, aerr := json.parse(transmute([]u8)strings.to_string(asb), allocator = context.temp_allocator)
		testing.expect(t, aerr == .None)
		if aerr == .None {
			arr := av.(json.Array)
			testing.expect_value(t, len(arr), 3)
			testing.expect_value(t, json_obj_str(arr[1].(json.Object), "mimeType", ""), "image/jpeg")
			testing.expect_value(t, json_obj_str(arr[2].(json.Object), "mimeType", ""), "image/webp")
			dec, derr := base64.decode(json_obj_str(arr[2].(json.Object), "data", ""), allocator = context.temp_allocator)
			testing.expect(t, derr == nil && string(dec) == string(ho_sample_webp()))
		}
	}

	// D) Caps & deduplication: >4 images capped at HANDOFF_CARRY_MAX_IMAGES (newest 4, chronological).
	{
		th := Store_Thread{id = strings.clone("t-cap"), last_provider = .Gemini, gemini_sid = strings.clone("gm-cap")}
		defer store_thread_destroy(&th)
		paths: [6]string
		for i in 0 ..< 6 {
			paths[i] = fmt.tprintf("%s/shot-%d.png", dir, i)
			_ = os.write_entire_file(paths[i], ho_sample_png())
			u := Store_Message{from_user = true, text = strings.clone(fmt.tprintf("shot %d", i))}
			append(&u.attachments, strings.clone(paths[i]))
			append(&th.messages, u)
		}
		// Attach paths[5] again on current turn -> deduplicated, so carried takes paths[1..4]!
		plan := handoff_build(&th, .Claude, "review all", context.temp_allocator, {paths[5]}, -1, "claude-opus-5-5")
		testing.expect_value(t, len(plan.carried_media), HANDOFF_CARRY_MAX_IMAGES)
		if len(plan.carried_media) == 4 {
			testing.expect_value(t, plan.carried_media[0], paths[1])
			testing.expect_value(t, plan.carried_media[1], paths[2])
			testing.expect_value(t, plan.carried_media[2], paths[3])
			testing.expect_value(t, plan.carried_media[3], paths[4])
		}
		testing.expect_value(t, len(plan.native_atts), 5)
		testing.expect_value(t, plan.native_atts[0], paths[5])
	}
}

// ── 6. Missing-file & corrupt-file resilience ────────────────────────────────

@(test)
test_handoff_missing_and_corrupt_file_resilience :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ho_test_dir("resilience")
	defer os.remove_all(dir)

	missing_png := fmt.tprintf("%s/deleted.png", dir)
	dir_png := fmt.tprintf("%s/subdir.png", dir)
	empty_png := fmt.tprintf("%s/empty.png", dir)
	bmp_as_png := fmt.tprintf("%s/fake-bmp.png", dir)
	enc_pdf := fmt.tprintf("%s/encrypted.pdf", dir)
	huge_pdf := fmt.tprintf("%s/too-many-pages.pdf", dir)
	good_png := fmt.tprintf("%s/good.png", dir)
	good_pdf := fmt.tprintf("%s/good.pdf", dir)

	_ = os.make_directory_all(dir_png)
	_ = os.write_entire_file(empty_png, "")
	bmp := [?]u8{'B', 'M', 0x00, 0x00, 0x00, 0x00}
	_ = os.write_entire_file(bmp_as_png, bmp[:])
	_ = os.write_entire_file(enc_pdf, ho_make_pdf(1, "/Encrypt 9 0 R "))
	_ = os.write_entire_file(huge_pdf, ho_make_pdf(PROMPT_PDF_MAX_PAGES + 1))
	_ = os.write_entire_file(good_png, ho_sample_png())
	_ = os.write_entire_file(good_pdf, ho_make_pdf(1))

	th := Store_Thread{id = strings.clone("t-res"), last_provider = .Gemini, gemini_sid = strings.clone("gm-r")}
	defer store_thread_destroy(&th)
	u := Store_Message{from_user = true, text = strings.clone("check these files")}
	for p in ([]string{missing_png, dir_png, empty_png, bmp_as_png, enc_pdf, huge_pdf, good_png, good_pdf}) {
		append(&u.attachments, strings.clone(p))
	}
	append(&th.messages, u)

	plan := handoff_build(&th, .Claude, "summarize", context.temp_allocator, nil, -1, "claude-opus-5-5")
	testing.expect(t, plan.is_handoff && utf8.valid_string(plan.prompt))
	testing.expect_value(t, len(plan.carried_media), 2)
	if len(plan.carried_media) == 2 {
		testing.expect_value(t, plan.carried_media[0], good_png)
		testing.expect_value(t, plan.carried_media[1], good_pdf)
	}
	// All original paths remain documented in [Attached files] for fallback awareness.
	testing.expect(t, strings.contains(plan.prompt, missing_png), "missing path stays in [Attached files]")
	testing.expect(t, strings.contains(plan.prompt, enc_pdf), "encrypted PDF stays in [Attached files]")
}

// ── 7. Zero memory leaks verification ────────────────────────────────────────

@(test)
test_handoff_zero_memory_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := ho_test_dir("leaks")
	defer os.remove_all(dir)

	png_path := fmt.tprintf("%s/shot.png", dir)
	pdf_path := fmt.tprintf("%s/doc.pdf", dir)
	_ = os.write_entire_file(png_path, ho_sample_png())
	_ = os.write_entire_file(pdf_path, ho_make_pdf(2))

	th := Store_Thread{id = strings.clone("t-leak"), last_provider = .Gemini, gemini_sid = strings.clone("gm-l")}
	defer store_thread_destroy(&th)
	for i in 0 ..< 10 {
		u := Store_Message{from_user = true, text = strings.clone(fmt.tprintf("msg %d %s", i, strings.repeat("z", 2000, context.temp_allocator)))}
		if i == 9 do append(&u.attachments, strings.clone(png_path), strings.clone(pdf_path))
		append(&th.messages, u)
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	{
		context.allocator = mem.tracking_allocator(&track)

		plan := handoff_build(&th, .Claude, "fix it", context.allocator, nil, -1, "claude-opus-5-5")
		testing.expect_value(t, len(plan.carried_media), 2)
		handoff_plan_destroy(&plan, context.allocator)

		p := build_effective_prompt(&th, .Codex, "fix it", context.allocator, nil, -1, "gpt-5.3-codex")
		delete(p, context.allocator)

		_, _, ok_i := prompt_image_sniff_file(png_path)
		_, _, ok_p := prompt_pdf_validate_file(pdf_path, PROMPT_PDF_MAX_PAGES)
		testing.expect(t, ok_i && ok_p)
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// ── 8. Headless Metal visual verification (DIRI_HANDOFF_PNG=<dir>) ───────────

@(test)
test_handoff_visual_frames :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)

	tmp, _ := os.temp_directory(context.temp_allocator)
	home := fmt.aprintf("%s/diri-ho-ui-%d", strings.trim_right(tmp, "/"), os.get_pid())
	wl_remove_tree(home)
	defer {wl_remove_tree(home); delete(home)}
	wl_mkdir_all(fmt.tprintf("%s/.diri-odin", home))
	png_dir, has_png := os.lookup_env("DIRI_HANDOFF_PNG", context.allocator)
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

	// Real 240x140 mockup screenshot PNG on disk so the inline thumbnail renders cleanly.
	shot_path := fmt.aprintf("%s/ui-layout-bug.png", home)
	defer delete(shot_path)
	shot_png := ho_make_ui_mockup_png(240, 140, context.allocator)
	defer delete(shot_png)
	_ = os.write_entire_file(shot_path, shot_png)

	if !sc_reset(t, home) do return
	th := &g_app.client.state.threads[0]
	delete(th.title)
	th.title = strings.clone("Settings alignment fix")
	delete(th.model_id)
	th.model_id = strings.clone("claude-opus-5-5")
	th.last_provider = .Claude
	th.ctx_used_tokens = 24_600
	th.ctx_window_tokens = 200_000

	// Helper to populate a Gemini -> Claude mid-thread switch with an attached screenshot.
	setup_thread :: proc(th: ^Store_Thread, shot_path: string, with_read_step: bool) {
		for &m in th.messages do store_message_destroy(&m)
		clear(&th.messages)

		u1 := Store_Message{
			from_user  = true,
			model_id   = strings.clone("gemini-4-neon-high"),
			text       = strings.clone("The primary button in [Image 1] sits off-center. Where does the extra left inset come from?"),
			started_at = diri_now_unix() - 90,
		}
		append(&u1.attachments, strings.clone(shot_path))
		u1.att_refs = att_refs_for(u1.text, len(u1.attachments))

		a1 := Store_Message{
			from_user   = false,
			model_id    = strings.clone("gemini-4-neon-high"),
			text        = strings.clone("The action row inherits the 34 px sidebar indent from settings_panel.odin instead of aligning with the card content column."),
			started_at  = diri_now_unix() - 80,
			worked_secs = 4,
		}

		u2 := Store_Message{
			from_user  = true,
			model_id   = strings.clone("claude-opus-5-5"),
			text       = strings.clone("Align that blue button with the heading above it."),
			started_at = diri_now_unix() - 18,
		}

		a2 := Store_Message{
			from_user          = false,
			model_id           = strings.clone("claude-opus-5-5"),
			text               = strings.clone("Aligned the primary button x-origin to the 84 px card heading gutter in settings_panel.odin and verified the layout bounds."),
			started_at         = diri_now_unix() - 15,
			worked_secs        = with_read_step ? 7 : 3,
			steps_expanded     = true,
			steps_user_toggled = true,
		}
		if with_read_step {
			append(&a2.steps, strings.clone("Read ui-layout-bug.png"))
			append(&a2.step_meta, Step_Meta{kind = .Read, status = .Done})
			append(&a2.steps, strings.clone("Edited src/settings_panel.odin"))
			append(&a2.step_meta, Step_Meta{kind = .Edit, status = .Done, add = 2, del = 2})
		} else {
			append(&a2.steps, strings.clone("Edited src/settings_panel.odin"))
			append(&a2.step_meta, Step_Meta{kind = .Edit, status = .Done, add = 2, del = 2})
		}
		append(&th.messages, u1, a1, u2, a2)
	}

	// Verify real handoff_build carries the screenshot natively on this exact thread shape!
	{
		check_th := Store_Thread{id = strings.clone("t-vis"), last_provider = .Gemini, gemini_sid = strings.clone("gm-v")}
		defer store_thread_destroy(&check_th)
		u1 := Store_Message{from_user = true, text = strings.clone("The primary button in [Image 1] sits off-center.")}
		append(&u1.attachments, strings.clone(shot_path))
		a1 := Store_Message{model_id = strings.clone("gemini-4-neon-high"), text = strings.clone("The action row inherits the sidebar indent.")}
		append(&check_th.messages, u1, a1)
		plan := handoff_build(&check_th, .Claude, "Align that blue button with the heading above it.", context.temp_allocator, nil, -1, "claude-opus-5-5")
		testing.expect_value(t, len(plan.carried_media), 1)
		testing.expect_value(t, plan.carried_media[0], shot_path)
	}

	// Shot 1: Before — switching Gemini -> Claude forced Claude to call Read ui-layout-bug.png.
	setup_thread(th, shot_path, with_read_step = true)
	g_app.dark_mode = true
	g_app.client.dirty_version += 1
	sync_app_from_daemon(&g_app)
	sc_settle()
	sc_shot("01-before-switch-read-step")

	// Shot 2: After (Dark) — Claude receives the screenshot natively across the switch (zero Read step).
	setup_thread(th, shot_path, with_read_step = false)
	g_app.dark_mode = true
	g_app.client.dirty_version += 1
	sync_app_from_daemon(&g_app)
	sc_settle()
	sc_shot("02-after-switch-native-carry-dark")

	// Shot 3: After (Light) — Light theme verification.
	g_app.dark_mode = false
	sc_settle()
	sc_shot("03-after-switch-native-carry-light")
}
