package cua

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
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
	"For web pages use cua_open with a URL: it opens a background tab (in the person's own browser when it is connected to Diri, else in Diri's headless browser) and returns the page as text with @eN refs, " +
	"then cua_act batches clicks, typing and Enter. Never bring an app to the front: open files and apps with cua_open too, " +
	"never with a shell `open` command, `osascript ... activate`, or keyboard shortcuts that switch apps. " +
	"Only pass foreground:true to cua_open when the person asked to see the app. " +
	"If a tool result has a `foreground` message, tell the person which app came to the front."

// Descriptions are what the model reads before every call: short, and they
// say which tool to reach for and how to keep the number of calls low.
@(private = "file")
mcp_tools_list_json :: proc() -> string {
	return `{"tools":[` +
		`{"name":"cua_open","description":"Start every web task here: opens the URL in a background tab and returns the page as text with @eN refs. Uses the person's browser (their sign-ins work) when connected, else Diri's headless browser (signed in to nothing). Pass find to get only lines containing a word, e.g. \"2025\" or \"price|total\". With app, or a file path, opens it on the desktop without taking the person's focus.","inputSchema":{"type":"object","properties":{"url":{"type":"string","description":"Web URL, or a file path"},"find":{"type":"string","description":"Only return lines containing this text; use | for alternatives"},"app":{"type":"string","description":"Open in this desktop app (bundle id, name or .app path) instead"},"foreground":{"type":"boolean","description":"Bring the app to the front. Only when the person asked to see it."},"max_chars":{"type":"integer"}}}},` +
		`{"name":"cua_act","description":"Run several steps in one call, then return what changed. Use @eN refs from the last snapshot. Page loads are awaited automatically, so batch the whole sequence (e.g. fill, then key Enter) instead of one step per call.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"find":{"type":"string","description":"Only return lines containing this text"},"actions":{"type":"array","items":{"type":"object","properties":{"op":{"type":"string","enum":["click","fill","key","scroll","wait","goto","swipe"]},"ref":{"type":"string","description":"e12 from a browser snapshot, or 12 from a desktop tree"},"text":{"type":"string","description":"fill: text to type. wait: text to wait for"},"submit":{"type":"boolean","description":"fill: press Enter after typing"},"key":{"type":"string","description":"Enter, Tab, Escape, Backspace, ArrowDown, PageDown, or one character"},"mods":{"type":"integer","description":"1 shift, 2 ctrl, 4 alt, 8 cmd"},"url":{"type":"string","description":"goto: URL, or back"},"dy":{"type":"number"},"dx":{"type":"number"},"x":{"type":"number"},"y":{"type":"number"},"x0":{"type":"number"},"y0":{"type":"number"},"x1":{"type":"number"},"y1":{"type":"number"},"double":{"type":"boolean"},"right":{"type":"boolean"},"duration_ms":{"type":"integer"},"trusted":{"type":"boolean","description":"Person's browser only: send this step as real input (for pages that ignore scripted events). Shows the browser's debugging bar briefly."}},"required":["op"]}},"agent_id":{"type":"string"},"stop_on_change":{"type":"boolean"}},"required":["surface","actions"]}},` +
		`{"name":"cua_observe","description":"Read a surface again. Browser tabs: text snapshot (default), diff since the last read, or screenshot only when layout or images matter. Desktop windows: accessibility tree, or vision for OCR.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"mode":{"type":"string","enum":["snapshot","diff","screenshot","tree","vision"]},"find":{"type":"string"},"max_nodes":{"type":"integer"},"agent_id":{"type":"string"}},"required":["surface"]}},` +
		`{"name":"cua_list_surfaces","description":"List desktop app windows, iOS simulators and browser tabs. Tabs of the person's browser show access: yours (opened by this chat), allowed, or ask (using it shows the person an approval card first). Not needed for new web pages: use cua_open.","inputSchema":{"type":"object","properties":{"filter":{"type":"string","description":"Substring of title, app, URL or kind"}}}},` +
		`{"name":"cua_lease","description":"Reserve a surface for this agent or release it. spawn_tab does the same as cua_open.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["acquire","release","spawn_tab","boot_sim"]},"surface":{"type":"string"},"agent_id":{"type":"string"},"url":{"type":"string"},"udid":{"type":"string"}},"required":["action"]}},` +
		`{"name":"cua_run_task","description":"Fill a form or run a short goal on a surface with the local router. Returns when done or when it needs you.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"agent_id":{"type":"string"},"goal":{"type":"string"},"data":{"type":"object","additionalProperties":{"type":"string"}},"max_steps":{"type":"integer"}},"required":["surface","goal"]}},` +
		`{"name":"check_permissions","description":"Check Accessibility and Screen Recording permissions (needed for desktop apps, not for cua_open).","inputSchema":{"type":"object","properties":{}}}` +
	`]}`
}

// Image for the current tools/call reply (screenshot mode); set by dispatch,
// consumed by mcp_handle_line.
g_mcp_image_b64: string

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

// Refs arrive as "e12"/"@e12" (browser) or 12/"12" (desktop tree).
@(private = "file")
jref :: proc(obj: json.Object) -> (num: u16, sref: string) {
	v, ok := obj["ref"]
	if !ok do return 0, ""
	#partial switch r in v {
	case json.Integer: return u16(max(0, int(r))), ""
	case json.Float:   return u16(max(0, int(r))), ""
	case json.String:
		t := strings.trim_prefix(strings.trim_space(r), "@")
		if n, nok := strconv.parse_int(t); nok do return u16(max(0, n)), ""
		return 0, t
	}
	return 0, ""
}

mcp_parse_actions_array :: proc(arr: json.Array, allocator := context.temp_allocator) -> [dynamic]Action {
	out := make([dynamic]Action, 0, len(arr), allocator)
	for item in arr {
		aobj, ok := item.(json.Object)
		if !ok do continue
		op := strings.to_lower(jstr(aobj, "op"), context.temp_allocator)
		switch op {
		case "click":
			rn, rs := jref(aobj)
			append(&out, Act_Click{
				ref    = rn,
				sref   = strings.clone(rs, allocator),
				x      = jf32(aobj, "x", 0.5),
				y      = jf32(aobj, "y", 0.5),
				double = jbool(aobj, "double", false),
				right  = jbool(aobj, "right", false),
			})
		case "fill", "type":
			rn, rs := jref(aobj)
			append(&out, Act_Fill{
				ref    = rn,
				sref   = strings.clone(rs, allocator),
				text   = strings.clone(jstr(aobj, "text"), allocator),
				submit = jbool(aobj, "submit", false),
			})
		case "key", "press":
			append(&out, Act_Key{
				key  = strings.clone(jstr(aobj, "key", "Enter"), allocator),
				mods = u8(max(0, jint(aobj, "mods", 0))),
			})
		case "scroll":
			rn, rs := jref(aobj)
			append(&out, Act_Scroll{
				ref  = rn,
				sref = strings.clone(rs, allocator),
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
			wt := jstr(aobj, "text")
			append(&out, Act_Wait_Idle{
				timeout_ms = u16(clamp(jint(aobj, "duration_ms", len(wt) > 0 ? 5000 : 80), 10, 60_000)),
				text       = strings.clone(wt, allocator),
			})
		case "goto", "navigate", "open":
			append(&out, Act_Goto{url = strings.clone(jstr(aobj, "url", jstr(aobj, "text")), allocator)})
		case "back":
			append(&out, Act_Goto{url = "back"})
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
		trace_backend(ctx.reg.mock_only ? "desktop" : "mixed")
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
		n_ext := 0
		if !ctx.reg.mock_only && ext_connect() do n_ext = ext_list_surfaces_json(&sb, filter, len(list) == 0)
		fmt.sbprintf(&sb, `],"count":%d}}`, len(list) + n_ext)
		return strings.to_string(sb), false

	case "cua_observe":
		surface := jstr(args, "surface")
		if ext_is_surface(surface) {
			trace_backend("extension")
			defer trace_tab_origin(surface)
			text, img, err := ext_observe(surface, strings.to_lower(jstr(args, "mode", "snapshot"), context.temp_allocator), jstr(args, "find"), jint(args, "max_chars", 0), allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			g_mcp_image_b64 = img
			return text, false
		}
		if surface_id_prefix(surface) == "tab" {
			trace_backend("headless")
			defer trace_tab_origin(surface)
			mode_b := strings.to_lower(jstr(args, "mode", "snapshot"), context.temp_allocator)
			text, img, err := ab_observe(surface, mode_b, jstr(args, "find"), jint(args, "max_chars", 0), allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			g_mcp_image_b64 = img
			return text, false
		}
		trace_backend("desktop")
		trace_scope(.Ax)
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

		if ext_is_surface(surface) {
			trace_backend("extension")
			defer trace_tab_origin(surface)
			raw, merr := json.marshal(arr, allocator = context.temp_allocator)
			if merr != nil do return strings.clone("could not read the actions", allocator), true
			text, err := ext_act(surface, string(raw), jstr(args, "find"), jint(args, "max_chars", 0), allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			return text, false
		}
		acts := mcp_parse_actions_array(arr, context.temp_allocator)
		if surface_id_prefix(surface) == "tab" {
			trace_backend("headless")
			defer trace_tab_origin(surface)
			sess, lerr := session_acquire(ctx.sm, surface, agent)
			if lerr != "" do return strings.clone(lerr, allocator), true
			text, err := ab_act(surface, acts[:], jstr(args, "find"), jint(args, "max_chars", 0), allocator, ctx.sm, sess)
			if len(err) > 0 do return strings.clone(err, allocator), true
			return text, false
		}
		trace_backend("desktop")
		trace_scope(.Ax)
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
		url := jstr(args, "url")
		app := jstr(args, "app")
		fg := jbool(args, "foreground", false)
		trace_set_origin_url(len(url) > 0 ? url : "")
		// Web pages go to the agent browser (background by construction, read as
		// text); files, named apps and foreground requests open on the desktop.
		if len(app) == 0 && !fg && ab_is_web_target(url) && !ctx.reg.mock_only {
			// The person's browser first (their sign-ins), Diri's headless one otherwise.
			if ext_connect() || ext_offer_setup() {
				trace_backend("extension")
				text, _, err, unreachable := ext_open(url, jstr(args, "find"), jint(args, "max_chars", 0), allocator)
				if !unreachable {
					if len(err) > 0 do return strings.clone(err, allocator), true
					return text, false
				}
			}
			trace_backend("headless")
			text, sid, err := ab_open(url, jstr(args, "find"), jint(args, "max_chars", 0), context.temp_allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			_, _ = session_acquire(ctx.sm, sid, jstr(args, "agent_id", DEFAULT_AGENT_ID))
			return strings.concatenate({EXT_LOGGED_OUT_NOTE, text}, allocator), false
		}
		trace_backend("desktop")
		trace_scope(.Ax)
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

		trace_backend("desktop")
		trace_scope(.Ax)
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
			// Used to need a browser started with --remote-debugging-port (or a
			// bridge extension nothing served), so it failed on every normal Mac.
			text, sid, err := ab_open(jstr(args, "url", "about:blank"), jstr(args, "find"), jint(args, "max_chars", 0), allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			_, _ = session_acquire(ctx.sm, sid, agent)
			return text, false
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
		g_mcp_image_b64 = ""
		trace_call_begin(len(trimmed)) // trace.odin
		payload, is_err := mcp_dispatch_tool(ctx, tname, targs, context.temp_allocator)
		tr := trace_call_end(tname, len(payload) + len(g_mcp_image_b64), is_err, is_err ? payload : "")
		strings.write_string(&sb, `,"result":{"isError":`)
		strings.write_string(&sb, is_err ? "true" : "false")
		strings.write_string(&sb, `,"content":[{"type":"text","text":`)
		write_json_string(&sb, payload)
		strings.write_byte(&sb, '}')
		if len(g_mcp_image_b64) > 0 {
			strings.write_string(&sb, `,{"type":"image","mimeType":"image/jpeg","data":`)
			write_json_string(&sb, g_mcp_image_b64)
			strings.write_byte(&sb, '}')
			g_mcp_image_b64 = ""
		}
		strings.write_string(&sb, `],`)
		trace_meta_json(&sb, tr)
		strings.write_string(&sb, `}}`)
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
			trace_mark_rx() // trace.odin: queue time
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
