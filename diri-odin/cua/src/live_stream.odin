package cua

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// LIVE COMPUTER REVIEW STREAM (`diri-cua` -> Diri Odin Daemon)
//
// After cua_open / cua_act / cua_observe / cua_skills / cua_close inside a Diri
// chat (DIRI_SESSION_ID + DIRI_SOCKET set), captures a compact JPEG frame into a
// bounded 32-step ring under `~/.diri-odin/cua-live/<thread_id>/` and sends a
// fire-and-forget `{"op":"cua_live",...}` notification to the daemon so Diri's
// side-by-side Computer review pane updates live with zero agent blocking.
// ═════════════════════════════════════════════════════════════════════════════

CUA_LIVE_RING_CAP :: 32

@(private = "file")
g_cua_live_step: int

cua_live_dir_for_thread :: proc(thread_id: string, allocator := context.temp_allocator) -> string {
	base := os.get_env("DIRI_CUA_LIVE_DIR", context.temp_allocator)
	if len(base) == 0 {
		home := os.get_env("HOME", context.temp_allocator)
		if len(home) == 0 do base = "/tmp/diri-cua-live"
		else do base = fmt.tprintf("%s/.diri-odin/cua-live", home)
	}
	// Sanitize thread_id for filesystem safety.
	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(thread_id) && i < 64; i += 1 {
		c := thread_id[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			strings.write_byte(&sb, c)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	safe := strings.to_string(sb)
	if len(safe) == 0 do safe = "default"
	return fmt.aprintf("%s/%s", base, safe, allocator = allocator)
}

// Formats a plain-English human caption for the Computer review scrubber bar.
cua_live_describe_step :: proc(tool_name: string, args: json.Object, allocator := context.temp_allocator) -> string {
	switch tool_name {
	case "cua_open":
		if u := strings.trim_space(jstr(args, "url")); len(u) > 0 {
			short := u
			if strings.has_prefix(short, "https://") do short = short[8:]
			else if strings.has_prefix(short, "http://") do short = short[7:]
			if len(short) > 48 do short = short[:48]
			return fmt.aprintf("Opened %s", short, allocator = allocator)
		}
		if a := strings.trim_space(jstr(args, "app")); len(a) > 0 {
			return fmt.aprintf("Opened %s", a, allocator = allocator)
		}
		return strings.clone("Opened page", allocator)

	case "cua_close":
		return strings.clone("Closed surface", allocator)

	case "cua_observe":
		m := jstr(args, "mode", "snapshot")
		if m == "screenshot" do return strings.clone("Captured screenshot", allocator)
		return strings.clone("Inspected page", allocator)

	case "cua_skills":
		act := jstr(args, "action")
		sk := jstr(args, "skill")
		if act == "run" && len(sk) > 0 {
			if av, has_l := args["args_list"]; has_l {
				if arr, ok_a := av.(json.Array); ok_a && len(arr) > 1 {
					return fmt.aprintf("Replayed %s (%dx)", sk, len(arr), allocator = allocator)
				}
			}
			return fmt.aprintf("Ran skill %s", sk, allocator = allocator)
		}
		return ""

	case "cua_act":
		av, has_a := args["actions"]
		if !has_a do return strings.clone("Updated page", allocator)
		arr, ok_a := av.(json.Array)
		if !ok_a || len(arr) == 0 do return strings.clone("Updated page", allocator)
		sb := strings.builder_make(allocator)
		shown := 0
		for item in arr {
			obj := item.(json.Object) or_continue
			op := strings.to_lower(jstr(obj, "op"), context.temp_allocator)
			name := strings.trim_space(jstr(obj, "name"))
			part := ""
			switch op {
			case "click":
				part = len(name) > 0 ? fmt.tprintf("Clicked %q", name) : "Clicked"
			case "fill", "type":
				part = len(name) > 0 ? fmt.tprintf("Filled %q", name) : "Typed text"
			case "select":
				val := strings.trim_space(jstr(obj, "text"))
				if len(name) > 0 && len(val) > 0 do part = fmt.tprintf("Selected %q in %q", val, name)
				else if len(name) > 0 do part = fmt.tprintf("Selected %q", name)
				else do part = "Selected option"
			case "drag", "swipe":
				fn := strings.trim_space(jstr(obj, "from_name"))
				tn := strings.trim_space(jstr(obj, "to_name"))
				if len(fn) > 0 && len(tn) > 0 do part = fmt.tprintf("Dragged %q to %q", fn, tn)
				else do part = "Dragged"
			case "scroll", "scroll_to":
				part = "Scrolled"
			case "key":
				k := jstr(obj, "key", "key")
				part = fmt.tprintf("Pressed %s", k)
			case "menu":
				p := jstr(obj, "path", jstr(obj, "text"))
				part = len(p) > 0 ? fmt.tprintf("Menu %s", p) : "Used menu"
			case "goto":
				part = fmt.tprintf("Navigated to %s", jstr(obj, "url"))
			case "upload":
				part = "Uploaded file"
			case "dialog":
				part = jbool(obj, "accept", true) ? "Accepted dialog" : "Dismissed dialog"
			}
			if len(part) == 0 do continue
			if shown > 0 do strings.write_string(&sb, " · ")
			strings.write_string(&sb, part)
			shown += 1
			if shown >= 2 do break
		}
		if len(arr) > 2 && shown >= 2 {
			fmt.sbprintf(&sb, " (+%d)", len(arr) - 2)
		}
		res := strings.to_string(sb)
		if len(res) == 0 do return strings.clone("Updated page", allocator)
		return res
	}
	return ""
}

cua_live_wire_line :: proc(
	thread_id, surface, host, url, title, action, image_path: string,
	step: int,
	ts_ms: i64,
	closed: bool,
	allocator := context.temp_allocator,
) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"op":"cua_live","thread_id":`)
	write_json_string(&sb, thread_id)
	strings.write_string(&sb, `,"surface":`)
	write_json_string(&sb, surface)
	strings.write_string(&sb, `,"host":`)
	write_json_string(&sb, host)
	strings.write_string(&sb, `,"url":`)
	write_json_string(&sb, url)
	strings.write_string(&sb, `,"title":`)
	write_json_string(&sb, title)
	strings.write_string(&sb, `,"action":`)
	write_json_string(&sb, action)
	strings.write_string(&sb, `,"image_path":`)
	write_json_string(&sb, image_path)
	fmt.sbprintf(&sb, `,"step":%d,"ts_ms":%d,"closed":%s}`, step, ts_ms, closed ? "true" : "false")
	strings.write_byte(&sb, '\n')
	return strings.to_string(sb)
}

@(private = "file")
cua_live_send_daemon :: proc(sock_path, line: string) -> bool {
	if len(sock_path) == 0 || len(line) == 0 do return false
	fd, _ := ext_dial(sock_path)
	if fd < 0 do return false
	defer posix.close(fd)
	data := transmute([]u8)line
	written := 0
	for written < len(data) {
		rem := len(data) - written
		n := posix.write(fd, raw_data(data[written:]), uint(rem))
		if n <= 0 do return false
		written += int(n)
	}
	return true
}

cua_live_write_jpeg :: proc(dir: string, step: int, jpeg_bytes: []u8, allocator := context.temp_allocator) -> (path: string, ok: bool) {
	if len(jpeg_bytes) == 0 do return "", false
	if !ext_ensure_dir(dir) do return "", false
	// Write atomically via temp file + rename so Metal never reads a half-written JPEG.
	tmp := fmt.tprintf("%s/.step-%04d.tmp", dir, step)
	dst := fmt.aprintf("%s/step-%04d.jpg", dir, step, allocator = allocator)
	if werr := os.write_entire_file(tmp, jpeg_bytes); werr != nil {
		return "", false
	}
	_ = posix.chmod(strings.clone_to_cstring(tmp, context.temp_allocator), {.IRUSR, .IWUSR})
	if posix.rename(strings.clone_to_cstring(tmp, context.temp_allocator), strings.clone_to_cstring(dst, context.temp_allocator)) != 0 {
		_ = os.remove(tmp)
		return "", false
	}
	// Prune older frames outside the 32-step ring buffer.
	if step > CUA_LIVE_RING_CAP {
		old := fmt.tprintf("%s/step-%04d.jpg", dir, step - CUA_LIVE_RING_CAP)
		_ = os.remove(old)
	}
	return dst, true
}

@(private = "file")
cua_live_extract_url_title :: proc(ctx: ^Mcp_Context, surface, payload: string, allocator := context.temp_allocator) -> (url, title, host: string) {
	// Parse header line like `[tab:ABC] Title | https://example.com` or `[win:123] Title | App`.
	if strings.has_prefix(surface, "r:") {
		rest := surface[2:]
		if c := strings.index_byte(rest, ':'); c > 0 do host = strings.clone(rest[:c], allocator)
	}
	if surface_id_prefix(surface) == "tab" {
		if t := ab_tab_find(surface); t != nil && len(t.last_url) > 0 {
			url = strings.clone(t.last_url, allocator)
		}
	}
	it := payload
	for line in strings.split_lines_iterator(&it) {
		t := strings.trim_space(line)
		if !strings.has_prefix(t, "[") do continue
		cb := strings.index_byte(t, ']')
		if cb <= 0 || cb + 1 >= len(t) do continue
		rest := strings.trim_space(t[cb + 1:])
		if bar := strings.index(rest, " | "); bar >= 0 {
			lhs := strings.trim_space(rest[:bar])
			rhs := strings.trim_space(rest[bar + 3:])
			if lhs == "changed" {
				if bar2 := strings.index(rhs, " | "); bar2 >= 0 {
					title = strings.clone(strings.trim_space(rhs[:bar2]), allocator)
					if len(url) == 0 do url = strings.clone(strings.trim_space(rhs[bar2 + 3:]), allocator)
				} else {
					title = strings.clone(rhs, allocator)
				}
			} else {
				title = strings.clone(lhs, allocator)
				if len(url) == 0 && (strings.has_prefix(rhs, "http://") || strings.has_prefix(rhs, "https://")) {
					url = strings.clone(rhs, allocator)
				}
			}
		} else {
			title = strings.clone(rest, allocator)
		}
		break
	}
	return
}

// Emits a live frame update to Diri Odin's daemon after a CUA tool finishes.
// Completely no-op outside a Diri chat session (0 overhead in CLI / unit tests).
cua_live_emit_after_tool :: proc(
	ctx: ^Mcp_Context,
	tool_name: string,
	args: json.Object,
	payload: string,
	existing_img_b64: string,
	is_err: bool,
) {
	if is_err || ctx == nil || ctx.reg.mock_only do return
	if tool_name != "cua_open" && tool_name != "cua_act" && tool_name != "cua_observe" && tool_name != "cua_skills" && tool_name != "cua_close" {
		return
	}
	sock := cua_ask_socket()
	tid := cua_ask_thread()
	if len(sock) == 0 || len(tid) == 0 do return

	action := cua_live_describe_step(tool_name, args, context.temp_allocator)
	if len(action) == 0 do return

	surface := mcp_resolve_surface_arg(ctx, args)
	if len(surface) == 0 do return

	closed := tool_name == "cua_close"
	img_path := ""
	if !closed {
		b64 := existing_img_b64
		if len(b64) == 0 {
			if ext_is_surface(surface) {
				_, b64, _ = ext_observe(surface, "screenshot", "", 0, context.temp_allocator)
			} else if surface_id_prefix(surface) == "tab" {
				_, b64, _ = ab_observe(surface, "screenshot", "", 0, context.temp_allocator)
			} else if surface_id_prefix(surface) == "win" {
				_, b64, _ = registry_capture_screenshot(ctx.reg, ctx.sm, surface, "live", false, 960, context.temp_allocator)
			}
		}
		if len(b64) > 0 {
			if raw, derr := base64.decode(b64, allocator = context.temp_allocator); derr == nil && len(raw) > 0 {
				g_cua_live_step += 1
				dir := cua_live_dir_for_thread(tid, context.temp_allocator)
				img_path, _ = cua_live_write_jpeg(dir, g_cua_live_step, raw, context.temp_allocator)
			}
		}
	}
	if len(img_path) == 0 && !closed do return
	if closed do g_cua_live_step += 1

	url, title, host := cua_live_extract_url_title(ctx, surface, payload, context.temp_allocator)
	if len(url) == 0 {
		if u := strings.trim_space(jstr(args, "url")); len(u) > 0 do url = u
	}
	ts_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	wire := cua_live_wire_line(tid, surface, host, url, title, action, img_path, g_cua_live_step, ts_ms, closed, context.temp_allocator)
	_ = cua_live_send_daemon(sock, wire)
}
