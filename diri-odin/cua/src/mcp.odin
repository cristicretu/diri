package cua

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED MCP JSON-RPC 2.0 SERVER (`diri-cua mcp`)
//
// Exposes 6 razor-sharp tools covering Browser tabs, macOS apps (TikTok, etc.),
// iOS Simulators, and iPhone Mirroring through ONE identical interface:
//   - cua_list_surfaces
//   - cua_observe
//   - cua_act
//   - cua_run_task
//   - cua_lease
//   - check_permissions
// ═════════════════════════════════════════════════════════════════════════════

MCP_PROTO_VERSION :: "2025-06-18"

Mcp_Context :: struct {
	reg: ^Surface_Registry,
	sm:  ^Session_Manager,
}

mcp_tool_catalog_text :: proc(allocator := context.allocator) -> string {
	return strings.clone(
`Diri CUA 0.1.0
  cua_list_surfaces: List browser tabs, desktop windows, iOS simulators, and iPhone Mirroring
  cua_observe: Read a compact @ref UI tree, incremental diff, or OCR vision view of a surface
  cua_act: Execute an atomic batch of click/fill/key/scroll/swipe actions and return the UI diff
  cua_open: Open a URL, file, or app in the background without taking the person's focus
  cua_run_task: Run a multi-step goal or form fill locally via System-0/System-1 with confidence escalation
  cua_lease: Acquire or release an exclusive surface lease, spawn a background tab, or boot a simulator
  check_permissions: Check macOS Accessibility and Screen Recording permissions
`,
		allocator,
	)
}

// Sent in `initialize`: clients put it in the model's context next to the tool list.
MCP_INSTRUCTIONS :: "Computer use runs in the background while the person keeps working on this Mac. " +
	"Never bring an app to the front: open pages, files and apps with cua_open (it opens them behind the person's current app, " +
	"and web pages in a background Chrome tab when Chrome allows it), never with a shell `open` command, `osascript ... activate`, " +
	"or keyboard shortcuts that switch apps. cua_observe reads and cua_act acts on background windows directly, so there is no need " +
	"to focus or raise anything first. Only pass foreground:true to cua_open when the person asked to see the app. " +
	"If a tool result has a `foreground` message, tell the person which app came to the front."

@(private = "file")
mcp_tools_list_json :: proc() -> string {
	return `{"tools":[` +
		`{"name":"cua_list_surfaces","description":"List all available surfaces (Chrome tabs, macOS app windows including background ones, iOS Simulators, iPhone Mirroring) with lease status.","inputSchema":{"type":"object","properties":{"filter":{"type":"string","description":"Optional substring filter on title, app, URL, or kind"}}}},` +
		`{"name":"cua_observe","description":"Read a surface as a compact @ref tree, incremental diff, or OCR vision view. Works on background and covered windows (accessibility and per-window capture); never focus or raise a window to read it.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"agent_id":{"type":"string"},"mode":{"type":"string","enum":["tree","diff","vision"]},"max_nodes":{"type":"integer"}},"required":["surface"]}},` +
		`{"name":"cua_act","description":"Execute an atomic batch of UI actions (click, fill, key, scroll, swipe, wait) on a surface in the background, returning the resulting UI diff. Actions go to the target app directly, so do not activate or focus it first. If the app came to the front anyway, the result has a foreground message and the person's app was put back.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"agent_id":{"type":"string"},"stop_on_change":{"type":"boolean"},"actions":{"type":"array","items":{"type":"object","properties":{"op":{"type":"string","enum":["click","fill","key","scroll","swipe","wait"]},"ref":{"type":"integer"},"text":{"type":"string"},"key":{"type":"string"},"mods":{"type":"integer"},"x":{"type":"number"},"y":{"type":"number"},"x0":{"type":"number"},"y0":{"type":"number"},"x1":{"type":"number"},"y1":{"type":"number"},"dx":{"type":"number"},"dy":{"type":"number"},"double":{"type":"boolean"},"right":{"type":"boolean"},"submit":{"type":"boolean"},"duration_ms":{"type":"integer"}},"required":["op"]}}},"required":["surface","actions"]}},` +
		`{"name":"cua_open","description":"Open a web page, file, or app without taking the person's focus. Web pages open in a background Chrome tab when Chrome's debugging port is on (the result names the tab surface); otherwise the app opens behind the person's current app. Use this instead of a shell open command. Then find the window with cua_list_surfaces.","inputSchema":{"type":"object","properties":{"url":{"type":"string","description":"URL or file path to open"},"app":{"type":"string","description":"Optional app: bundle id, name, or .app path"},"foreground":{"type":"boolean","description":"Bring the app to the front. Only when the person asked to see it."}}}},` +
		`{"name":"cua_run_task","description":"Delegate a multi-step navigation or form-fill sub-goal to the local fast System-0/System-1 router. Escalates back to you if confidence drops below threshold.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"agent_id":{"type":"string"},"goal":{"type":"string"},"data":{"type":"object","additionalProperties":{"type":"string"}},"max_steps":{"type":"integer"}},"required":["surface","goal"]}},` +
		`{"name":"cua_lease","description":"Acquire or release an exclusive surface lease for parallel agents, open a background Chrome tab (spawn_tab, never selected or raised), or boot a headless iOS Simulator.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["acquire","release","spawn_tab","boot_sim"]},"surface":{"type":"string"},"agent_id":{"type":"string"},"url":{"type":"string"},"udid":{"type":"string"}},"required":["action"]}},` +
		`{"name":"check_permissions","description":"Check Accessibility and Screen Recording permissions and current daemon memory usage.","inputSchema":{"type":"object","properties":{}}}` +
	`]}`
}

@(private = "file")
jstr :: proc(obj: json.Object, key: string, def := "") -> string {
	v, ok := obj[key]
	if !ok do return def
	if s, ok_s := v.(json.String); ok_s do return s
	return def
}

@(private = "file")
jint :: proc(obj: json.Object, key: string, def := 0) -> int {
	v, ok := obj[key]
	if !ok do return def
	if i, ok_i := v.(json.Integer); ok_i do return int(i)
	if f, ok_f := v.(json.Float); ok_f do return int(f)
	return def
}

@(private = "file")
jf32 :: proc(obj: json.Object, key: string, def: f32 = 0) -> f32 {
	v, ok := obj[key]
	if !ok do return def
	if f, ok_f := v.(json.Float); ok_f do return f32(f)
	if i, ok_i := v.(json.Integer); ok_i do return f32(i)
	return def
}

@(private = "file")
jbool :: proc(obj: json.Object, key: string, def := false) -> bool {
	v, ok := obj[key]
	if !ok do return def
	if b, ok_b := v.(json.Boolean); ok_b do return b
	return def
}

mcp_parse_actions_array :: proc(arr: json.Array, allocator := context.temp_allocator) -> [dynamic]Action {
	out := make([dynamic]Action, 0, len(arr), allocator)
	for item in arr {
		aobj, ok := item.(json.Object)
		if !ok do continue
		op := strings.to_lower(jstr(aobj, "op"), context.temp_allocator)
		switch op {
		case "click":
			append(&out, Act_Click{
				ref    = u16(max(0, jint(aobj, "ref", 0))),
				x      = jf32(aobj, "x", 0.5),
				y      = jf32(aobj, "y", 0.5),
				double = jbool(aobj, "double", false),
				right  = jbool(aobj, "right", false),
			})
		case "fill":
			append(&out, Act_Fill{
				ref    = u16(max(0, jint(aobj, "ref", 0))),
				text   = strings.clone(jstr(aobj, "text"), allocator),
				submit = jbool(aobj, "submit", false),
			})
		case "key":
			append(&out, Act_Key{
				key  = strings.clone(jstr(aobj, "key", "Enter"), allocator),
				mods = u8(max(0, jint(aobj, "mods", 0))),
			})
		case "scroll":
			append(&out, Act_Scroll{
				ref = u16(max(0, jint(aobj, "ref", 0))),
				dx  = jf32(aobj, "dx", 0),
				dy  = jf32(aobj, "dy", 360),
			})
		case "swipe":
			append(&out, Act_Swipe{
				x0          = jf32(aobj, "x0", 0.5),
				y0          = jf32(aobj, "y0", 0.75),
				x1          = jf32(aobj, "x1", 0.5),
				y1          = jf32(aobj, "y1", 0.25),
				duration_ms = u16(max(20, jint(aobj, "duration_ms", 180))),
			})
		case "wait":
			append(&out, Act_Wait_Idle{
				timeout_ms = u16(max(10, jint(aobj, "duration_ms", 80))),
			})
		}
	}
	return out
}

mcp_dispatch_tool :: proc(
	ctx: ^Mcp_Context,
	tool_name: string,
	args: json.Object,
	allocator := context.allocator,
) -> (payload: string, is_error: bool) {
	switch tool_name {
	case "check_permissions":
		p := cua_hal_check_permissions()
		rss_mb := f64(cua_hal_process_rss_bytes()) / (1024.0 * 1024.0)
		return fmt.aprintf(
			`{{"accessibility":%s,"screen_recording":%s,"rss_mb":%.2f,"active_sessions":%d,"llama_available":%s,"llama_loaded":%s}}`,
			p.accessibility ? "true" : "false",
			p.screen_recording ? "true" : "false",
			rss_mb,
			session_active_count(ctx.sm),
			cua_llama_is_available() ? "true" : "false",
			cua_llama_is_loaded() ? "true" : "false",
			allocator = allocator,
		), false

	case "cua_list_surfaces":
		filter := jstr(args, "filter", "")
		list := registry_list_surfaces(ctx.reg, ctx.sm, filter, context.temp_allocator)
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		strings.write_string(&sb, `{"surfaces":[`)
		for info, idx in list {
			if idx > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"id":`)
			write_json_string(&sb, info.id)
			strings.write_string(&sb, `,"kind":`)
			write_json_string(&sb, surface_kind_str(info.kind))
			strings.write_string(&sb, `,"title":`)
			write_json_string(&sb, info.title)
			strings.write_string(&sb, `,"app_or_url":`)
			write_json_string(&sb, info.app_or_url)
			if len(info.leased_by) > 0 {
				strings.write_string(&sb, `,"leased_by":`)
				write_json_string(&sb, info.leased_by)
			}
			strings.write_byte(&sb, '}')
		}
		fmt.sbprintf(&sb, `],"count":%d}}`, len(list))
		return strings.to_string(sb), false

	case "cua_observe":
		surface := jstr(args, "surface")
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		mode_s := strings.to_lower(jstr(args, "mode", "diff"), context.temp_allocator)
		mode := Observe_Mode.Diff
		if mode_s == "tree" do mode = .Tree
		if mode_s == "vision" do mode = .Vision
		max_n := jint(args, "max_nodes", 120)

		text, err := registry_observe(ctx.reg, ctx.sm, surface, agent, mode, max_n, allocator)
		if len(err) > 0 {
			delete(text)
			return strings.clone(err, allocator), true
		}
		return text, false

	case "cua_act":
		surface := jstr(args, "surface")
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		stop_ch := jbool(args, "stop_on_change", false)
		arr_v, has_a := args["actions"]
		if !has_a do return strings.clone("actions array is required", allocator), true
		arr, ok_a := arr_v.(json.Array)
		if !ok_a do return strings.clone("actions must be an array", allocator), true

		acts := mcp_parse_actions_array(arr, context.temp_allocator)
		rep := session_act_batch(ctx.reg, ctx.sm, surface, agent, acts[:], stop_ch, context.temp_allocator)
		if len(rep.error_msg) > 0 && rep.executed == 0 {
			return strings.clone(rep.error_msg, allocator), true
		}
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		fmt.sbprintf(&sb, `{{"executed":%d,"stopped_early":%s,"elapsed_ms":%.2f,"diff":`,
			rep.executed, rep.stopped_early ? "true" : "false", rep.elapsed_ms)
		write_json_string(&sb, rep.diff_text)
		if len(rep.error_msg) > 0 {
			strings.write_string(&sb, `,"error":`)
			write_json_string(&sb, rep.error_msg)
		}
		if len(rep.foreground) > 0 {
			strings.write_string(&sb, `,"foreground":`)
			write_json_string(&sb, rep.foreground)
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb), false

	case "cua_open":
		rep := open_target(ctx.reg, jstr(args, "url"), jstr(args, "app"), jbool(args, "foreground", false), context.temp_allocator)
		if !rep.ok do return strings.clone(rep.error, allocator), true
		return open_report_json(rep, allocator), false

	case "cua_run_task":
		surface := jstr(args, "surface")
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		goal := jstr(args, "goal")
		max_steps := jint(args, "max_steps", 12)

		entries := make([dynamic]Data_Entry, 0, 16, context.temp_allocator)
		if dv, has_d := args["data"]; has_d {
			if dobj, ok_d := dv.(json.Object); ok_d {
				for k, v in dobj {
					if sv, ok_s := v.(json.String); ok_s {
						append(&entries, Data_Entry{key = k, value = sv})
					}
				}
			}
		}

		rep := brain_run_task(ctx.reg, ctx.sm, surface, agent, goal, entries[:], max_steps, context.temp_allocator)
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		fmt.sbprintf(&sb,
			`{{"completed":%s,"needs_escalation":%s,"steps":%d,"batch_fills":%d,"tier":%d,"min_confidence":%.3f,"elapsed_ms":%.2f,"reason":`,
			rep.completed ? "true" : "false",
			rep.needs_escalation ? "true" : "false",
			rep.steps,
			rep.batch_fills,
			rep.tier_used,
			rep.min_confidence,
			rep.elapsed_ms,
		)
		write_json_string(&sb, rep.reason)
		strings.write_string(&sb, `,"state":`)
		write_json_string(&sb, rep.final_state)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb), false

	case "cua_lease":
		action := strings.to_lower(jstr(args, "action"), context.temp_allocator)
		surface := jstr(args, "surface")
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		switch action {
		case "acquire":
			s, err := session_acquire(ctx.sm, surface, agent)
			if err != "" do return strings.clone(err, allocator), true
			return fmt.aprintf(`{{"ok":true,"slot":%d,"surface":"%s","agent":"%s","rgba":%d}}`, s.slot, s.surface_id, s.agent_id, s.rgba, allocator = allocator), false
		case "release":
			ok := session_release(ctx.sm, surface, agent)
			return fmt.aprintf(`{{"ok":%s,"surface":"%s"}}`, ok ? "true" : "false", surface, allocator = allocator), false
		case "spawn_tab":
			url := jstr(args, "url", "about:blank")
			info, ok := cdp_spawn_background_tab(url, ctx.reg.cdp_port, context.temp_allocator)
			if !ok do return strings.clone("could not spawn Chrome tab (is CDP or Diri Tab Bridge connected?)", allocator), true
			_, _ = session_acquire(ctx.sm, info.id, agent)
			return fmt.aprintf(`{{"ok":true,"surface":"%s","url":"%s"}}`, info.id, info.app_or_url, allocator = allocator), false
		case "boot_sim":
			udid := jstr(args, "udid")
			ok := cua_sim_boot_headless(strings.clone_to_cstring(udid, context.temp_allocator))
			if !ok do return strings.clone("could not boot simulator", allocator), true
			return fmt.aprintf(`{{"ok":true,"surface":"sim:%s"}}`, udid, allocator = allocator), false
		}
		return strings.clone("unknown lease action", allocator), true
	}

	return fmt.aprintf("unknown tool: %s", tool_name, allocator = allocator), true
}

@(private = "file")
write_id_json :: proc(sb: ^strings.Builder, id_val: json.Value, has_id: bool) {
	if !has_id {
		strings.write_string(sb, "null")
		return
	}
	switch v in id_val {
	case json.Integer: fmt.sbprintf(sb, "%d", v)
	case json.Float:   fmt.sbprintf(sb, "%.0f", v)
	case json.String:  write_json_string(sb, v)
	case json.Null, json.Boolean, json.Array, json.Object:
		strings.write_string(sb, "null")
	}
}

// Processes a single JSON-RPC 2.0 MCP line and returns the response JSON (empty for notifications).
mcp_handle_line :: proc(
	ctx: ^Mcp_Context,
	line: string,
	allocator := context.allocator,
) -> (resp: string, has_resp: bool) {
	trimmed := strings.trim_space(line)
	if len(trimmed) == 0 do return "", false

	val, perr := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator)
	if perr != .None {
		return strings.clone(`{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}`, allocator), true
	}
	root, is_obj := val.(json.Object)
	if !is_obj {
		return strings.clone(`{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}`, allocator), true
	}

	id_val, has_id := root["id"]
	method := jstr(root, "method")

	// Notifications have no id and expect no reply
	if !has_id || strings.has_prefix(method, "notifications/") {
		return "", false
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"jsonrpc":"2.0","id":`)
	write_id_json(&sb, id_val, has_id)

	switch method {
	case "initialize":
		fmt.sbprintf(&sb,
			`,"result":{{"protocolVersion":"%s","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"diri-cua","version":"%s"}},"instructions":`,
			MCP_PROTO_VERSION, DIRI_CUA_VERSION,
		)
		write_json_string(&sb, MCP_INSTRUCTIONS)
		strings.write_string(&sb, `}}`)
	case "ping":
		strings.write_string(&sb, `,"result":{}}`)
	case "tools/list":
		strings.write_string(&sb, `,"result":`)
		strings.write_string(&sb, mcp_tools_list_json())
		strings.write_byte(&sb, '}')
	case "tools/call":
		params, ok_p := root["params"].(json.Object)
		if !ok_p {
			strings.write_string(&sb, `,"error":{"code":-32602,"message":"Missing params"}}`)
			return strings.to_string(sb), true
		}
		tname := jstr(params, "name")
		targs: json.Object
		if av, has_a := params["arguments"]; has_a {
			if ao, ok_ao := av.(json.Object); ok_ao {
				targs = ao
			}
		}
		payload, is_err := mcp_dispatch_tool(ctx, tname, targs, context.temp_allocator)
		strings.write_string(&sb, `,"result":{"isError":`)
		strings.write_string(&sb, is_err ? "true" : "false")
		strings.write_string(&sb, `,"content":[{"type":"text","text":`)
		write_json_string(&sb, payload)
		strings.write_string(&sb, `}]}}`)
	case:
		strings.write_string(&sb, `,"error":{"code":-32601,"message":"Method not found"}}`)
	}
	return strings.to_string(sb), true
}

// Blocking stdio JSON-RPC 2.0 MCP loop (`diri-cua mcp`).
mcp_run_stdio :: proc(ctx: ^Mcp_Context) {
	buf := make([dynamic]u8, 0, 8192)
	defer delete(buf)
	tmp: [4096]u8

	for {
		n, rerr := os.read(os.stdin, tmp[:])
		if n > 0 {
			append(&buf, ..tmp[:n])
			for {
				nl := -1
				for i := 0; i < len(buf); i += 1 {
					if buf[i] == '\n' {
						nl = i
						break
					}
				}
				if nl < 0 do break
				line := string(buf[:nl])
				resp, has_resp := mcp_handle_line(ctx, line, context.temp_allocator)
				if has_resp && len(resp) > 0 {
					_, _ = os.write(os.stdout, transmute([]u8)resp)
					_, _ = os.write(os.stdout, transmute([]u8)string("\n"))
				}
				rem := len(buf) - (nl + 1)
				if rem > 0 do copy(buf[:rem], buf[nl + 1:])
				resize(&buf, rem)
				free_all(context.temp_allocator)
			}
		}
		if rerr != nil || n == 0 do break
	}
}
