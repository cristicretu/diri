package diri

import "../sysport/posix"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
pi_test_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/diri-pi-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
pi_sample_png :: proc() -> []u8 {
	// Valid 1x1 PNG header + payload bytes
	@(static) data := [?]u8{
		0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A,
		0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R',
		0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
		0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE,
	}
	return data[:]
}

@(private = "file")
pi_sample_jpeg :: proc() -> []u8 {
	@(static) data := [?]u8{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0xFF, 0xD9}
	return data[:]
}

@(private = "file")
pi_sample_webp :: proc() -> []u8 {
	@(static) data := [?]u8{'R', 'I', 'F', 'F', 0x10, 0x00, 0x00, 0x00, 'W', 'E', 'B', 'P', 'V', 'P', '8', ' '}
	return data[:]
}

@(private = "file")
pi_sample_gif :: proc() -> []u8 {
	@(static) data := [?]u8{'G', 'I', 'F', '8', '9', 'a', 0x01, 0x00, 0x01, 0x00}
	return data[:]
}

@(test)
test_prompt_image_mime_sniffing :: proc(t: ^testing.T) {
	testing.expect_value(t, prompt_image_mime_from_bytes(pi_sample_png()), "image/png")
	testing.expect_value(t, prompt_image_mime_from_bytes(pi_sample_jpeg()), "image/jpeg")
	testing.expect_value(t, prompt_image_mime_from_bytes(pi_sample_gif()), "image/gif")
	testing.expect_value(t, prompt_image_mime_from_bytes(pi_sample_webp()), "image/webp")
	// Unsupported or malformed payloads return "" so they fall back to path-only.
	bmp := [?]u8{'B', 'M', 0x10, 0x00, 0x00, 0x00}
	pdf := [?]u8{'%', 'P', 'D', 'F', '-', '1', '.', '7'}
	short_png := [?]u8{0x89, 'P', 'N', 'G'}
	testing.expect_value(t, prompt_image_mime_from_bytes(bmp[:]), "")
	testing.expect_value(t, prompt_image_mime_from_bytes(pdf[:]), "")
	testing.expect_value(t, prompt_image_mime_from_bytes(short_png[:]), "")
	testing.expect_value(t, prompt_image_mime_from_bytes(nil), "")
}

@(test)
test_claude_user_message_inlines_images_and_sniffs_mime :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := pi_test_dir("claude")
	defer os.remove_all(dir)

	png_path := fmt.tprintf("%s/shot.png", dir)
	misnamed_jpg := fmt.tprintf("%s/actually-jpeg.png", dir)
	bmp_path := fmt.tprintf("%s/raw.bmp", dir)
	txt_path := fmt.tprintf("%s/notes.txt", dir)
	missing_path := fmt.tprintf("%s/missing.png", dir)

	_ = os.write_entire_file(png_path, pi_sample_png())
	_ = os.write_entire_file(misnamed_jpg, pi_sample_jpeg())
	bmp := [?]u8{'B', 'M', 0x00, 0x00, 0x00, 0x00}
	_ = os.write_entire_file(bmp_path, bmp[:])
	_ = os.write_entire_file(txt_path, "plain text")

	atts := [?]string{png_path, misnamed_jpg, bmp_path, txt_path, missing_path}
	wire := ask_claude_user_message("compare [Image 1] and [Image 2]", "k-img-1", "", atts[:])

	val, err := json.parse(transmute([]u8)wire, allocator = context.temp_allocator)
	testing.expect(t, err == .None, "Claude user message must be valid JSON")
	if err != .None do return

	root := val.(json.Object)
	testing.expect_value(t, json_obj_str(root, "type", ""), "user")
	testing.expect_value(t, json_obj_str(root, "uuid", ""), claude_msg_uuid("k-img-1"))

	msg := root["message"].(json.Object)
	content := msg["content"].(json.Array)
	// PNG + misnamed JPEG precede the text block (Claude Code requires media before text for `/skill`).
	// BMP, TXT and missing file are skipped cleanly.
	testing.expect_value(t, len(content), 3)
	if len(content) != 3 do return

	c0 := content[0].(json.Object)
	testing.expect_value(t, json_obj_str(c0, "type", ""), "image")
	s0 := c0["source"].(json.Object)
	testing.expect_value(t, json_obj_str(s0, "type", ""), "base64")
	testing.expect_value(t, json_obj_str(s0, "media_type", ""), "image/png")
	dec0, d0_err := base64.decode(json_obj_str(s0, "data", ""), allocator = context.temp_allocator)
	testing.expect(t, d0_err == nil && string(dec0) == string(pi_sample_png()), "PNG bytes round-trip")

	c1 := content[1].(json.Object)
	testing.expect_value(t, json_obj_str(c1, "type", ""), "image")
	s1 := c1["source"].(json.Object)
	testing.expect_value(t, json_obj_str(s1, "media_type", ""), "image/jpeg") // sniffed, not .png extension
	dec1, d1_err := base64.decode(json_obj_str(s1, "data", ""), allocator = context.temp_allocator)
	testing.expect(t, d1_err == nil && string(dec1) == string(pi_sample_jpeg()), "JPEG bytes round-trip")

	c2 := content[2].(json.Object)
	testing.expect_value(t, json_obj_str(c2, "type", ""), "text")
	testing.expect_value(t, json_obj_str(c2, "text", ""), "compare [Image 1] and [Image 2]")
}

@(test)
test_prompt_images_budget_skips_overflow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := pi_test_dir("budget")
	defer os.remove_all(dir)

	p1 := fmt.tprintf("%s/one.png", dir)
	p2 := fmt.tprintf("%s/two.png", dir)
	_ = os.write_entire_file(p1, pi_sample_png())
	_ = os.write_entire_file(p2, pi_sample_png())

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `[{"type":"text","text":"hi"}`)
	// Tight budget fits only the first small PNG (~44 b64 bytes + 128 overhead = 172), not the second.
	budget := 220
	written := prompt_images_write_claude(&sb, {p1, p2}, &budget)
	strings.write_byte(&sb, ']')
	testing.expect_value(t, written, 1)

	val, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	if err == .None do testing.expect_value(t, len(val.(json.Array)), 2)
}

@(private = "file")
pi_read_pipe_lines :: proc(fd: i32) -> []string {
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

@(test)
test_acp_prompt_images_follow_capability_and_handoff :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := pi_test_dir("acp")
	defer os.remove_all(dir)

	png_path := fmt.tprintf("%s/a.png", dir)
	webp_path := fmt.tprintf("%s/b.webp", dir)
	_ = os.write_entire_file(png_path, pi_sample_png())
	_ = os.write_entire_file(webp_path, pi_sample_webp())

	// Case 1: agent advertises promptCapabilities.image = true (like `agy acp`).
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
		append(&d.state.threads, Store_Thread{id = strings.clone("t-img"), model_id = strings.clone("gemini-4-neon-high"), cwd = strings.clone("/tmp")})
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-img"), msg_idx = 0, provider = .Gemini, model_id = strings.clone("gemini-4-neon-high"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(fds[1])})
		defer {
			for &j in d.jobs do daemon_job_destroy(&j)
			delete(d.jobs)
		}

		job := &d.jobs[0]
		acp_job_begin(&d, job, "check [Image 1]", "", "/tmp", .Default, {png_path})
		_ = pi_read_pipe_lines(i32(fds[0])) // drain initialize

		acp_job_line(&d, job, `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"version":"1.6.4"},"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"audio":true}}}}`)
		testing.expect(t, job.acp.can_image, "initialize must record promptCapabilities.image")
		_ = pi_read_pipe_lines(i32(fds[0])) // drain session/new

		acp_job_line(&d, job, `{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-1"}}`)
		lines := pi_read_pipe_lines(i32(fds[0]))
		testing.expect_value(t, len(lines), 1)
		if len(lines) == 1 {
			v, err := json.parse(transmute([]u8)lines[0], allocator = context.temp_allocator)
			testing.expect(t, err == .None)
			if err == .None {
				req := v.(json.Object)
				testing.expect_value(t, json_obj_str(req, "method", ""), "session/prompt")
				prompt := req["params"].(json.Object)["prompt"].(json.Array)
				testing.expect_value(t, len(prompt), 2)
				if len(prompt) == 2 {
					img := prompt[1].(json.Object)
					testing.expect_value(t, json_obj_str(img, "type", ""), "image")
					testing.expect_value(t, json_obj_str(img, "mimeType", ""), "image/png")
					dec, derr := base64.decode(json_obj_str(img, "data", ""), allocator = context.temp_allocator)
					testing.expect(t, derr == nil && string(dec) == string(pi_sample_png()))
				}
			}
		}

		// Live follow-up sends its own attached image block too.
		live_key, ok_live := acp_live_send(job, "and [Image 1]", {webp_path})
		defer delete(live_key)
		testing.expect(t, ok_live)
		live_lines := pi_read_pipe_lines(i32(fds[0]))
		testing.expect_value(t, len(live_lines), 1)
		if len(live_lines) == 1 {
			v, err := json.parse(transmute([]u8)live_lines[0], allocator = context.temp_allocator)
			testing.expect(t, err == .None)
			if err == .None {
				prompt := v.(json.Object)["params"].(json.Object)["prompt"].(json.Array)
				testing.expect_value(t, len(prompt), 2)
				if len(prompt) == 2 {
					img := prompt[1].(json.Object)
					testing.expect_value(t, json_obj_str(img, "mimeType", ""), "image/webp")
				}
			}
		}

		// Daemon handoff preserves can_image and images.
		hsb := strings.builder_make(context.temp_allocator)
		strings.write_byte(&hsb, '{')
		strings.write_string(&hsb, `"x":1`)
		acp_handoff_write(&hsb, job)
		strings.write_byte(&hsb, '}')
		hv, herr := json.parse(transmute([]u8)strings.to_string(hsb), allocator = context.temp_allocator)
		testing.expect(t, herr == .None)
		if herr == .None {
			restored: Daemon_Job
			acp_handoff_read(hv.(json.Object), &restored)
			defer acp_run_free(&restored)
			testing.expect(t, restored.acp != nil && restored.acp.can_image, "handoff preserves can_image")
			testing.expect_value(t, restored.acp.images, png_path)
		}
	}

	// Case 2: agent does NOT advertise promptCapabilities.image -> sends text only.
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
		append(&d.state.threads, Store_Thread{id = strings.clone("t-noimg"), model_id = strings.clone("acp:opencode"), cwd = strings.clone("/tmp")})
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-noimg"), msg_idx = 0, provider = .Acp, model_id = strings.clone("acp:opencode"), pid = -1, stdout_fd = -1, stderr_fd = -1, stdin_fd = i32(fds[1])})
		defer {
			for &j in d.jobs do daemon_job_destroy(&j)
			delete(d.jobs)
		}

		job := &d.jobs[0]
		acp_job_begin(&d, job, "check [Image 1]", "", "/tmp", .Default, {png_path})
		_ = pi_read_pipe_lines(i32(fds[0]))

		acp_job_line(&d, job, `{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}`)
		testing.expect(t, !job.acp.can_image)
		_ = pi_read_pipe_lines(i32(fds[0]))

		acp_job_line(&d, job, `{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s-2"}}`)
		lines := pi_read_pipe_lines(i32(fds[0]))
		testing.expect_value(t, len(lines), 1)
		if len(lines) == 1 {
			v, err := json.parse(transmute([]u8)lines[0], allocator = context.temp_allocator)
			testing.expect(t, err == .None)
			if err == .None {
				prompt := v.(json.Object)["params"].(json.Object)["prompt"].(json.Array)
				testing.expect_value(t, len(prompt), 1) // text only
			}
		}
	}
}
