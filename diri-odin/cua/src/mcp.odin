package cua

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED MCP JSON-RPC 2.0 SERVER (`diri-cua mcp`)
//
// Exposes 9 razor-sharp, low-token tools covering Browser tabs (user's browser
// via extension + headless Chromium), macOS apps (batched AX + SkyLight + SCK),
// iOS Simulators, and iPhone Mirroring through ONE identical interface:
//   - cua_open
//   - cua_act
//   - cua_observe
//   - cua_find
//   - cua_close
//   - cua_list_surfaces
//   - cua_lease
//   - cua_run_task
//   - check_permissions
// ═════════════════════════════════════════════════════════════════════════════

MCP_PROTO_VERSION :: "2025-06-18"

Mcp_Context :: struct {
	reg:          ^Surface_Registry,
	sm:           ^Session_Manager,
	skills:       ^Skill_Engine,
	rec:          ^Recorder_State,
	watches:      ^Watch_Registry,
	repl:         ^Repl_State,
	last_surface: string,
	text_only:    bool,
}

mcp_set_last_surface :: proc(ctx: ^Mcp_Context, sid: string) {
	if len(sid) == 0 do return
	delete(ctx.last_surface)
	ctx.last_surface = strings.clone(sid)
}

mcp_resolve_surface_arg :: proc(ctx: ^Mcp_Context, args: json.Object) -> string {
	s := strings.trim_space(jstr(args, "surface"))
	if len(s) > 0 {
		if ctx != nil && ctx.reg != nil && continuity_is_logical_alias(s) {
			if resolved, rok, _ := continuity_resolve_surface(ctx.reg, ctx.sm, s, context.temp_allocator); rok {
				return resolved
			}
		}
		return s
	}
	return ctx.last_surface
}

mcp_tool_catalog_text :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf(
`Diri CUA %s
  cua_run_task: Delegate a UI goal to Diri's fast executor (@Fast / Haiku low-effort) or run local zero-cost form fill
  cua_skills: Replay learned App Skills with zero model calls, or learn/trace/save/repair repeatable app workflows
  cua_record: Record chaptered H.264 QA videos (start/chapter/check/stop) playable inline inside Diri chat
  cua_watch: Watch any Browser (including background tabs), Desktop, or Mirrored iPhone UI region for real messages/changes at zero idle LLM cost
  cua_stream: Stream any desktop window, mirrored iPhone, or headless browser tab live over WebSocket with LAN/Tailscale URLs and interactive touch-to-click
  cua_open: Open a URL, file, or app in the background without taking the person's focus
  cua_act: Execute an atomic batch of click/fill/key/scroll/drag/hover/menu/select/wait actions and return the UI diff
  cua_repl: Persistent JS REPL with Playwright-style page + desktop computer APIs (variables persist across turns)
  cua_observe: Read a compact @ref UI tree, incremental diff, screenshot (optional SoM), or OCR vision view of any surface
  cua_find: Query elements on a surface by role or text and return matching @refs
  cua_close: Close an agent-opened browser tab or desktop window cleanly
  cua_list_surfaces: List browser tabs, desktop windows, iOS simulators, and iPhone Mirroring
  cua_lease: Acquire or release a surface lease, manage session-owned virtual displays, spawn a background tab, or boot a simulator
  check_permissions: Check macOS Accessibility, Screen Recording, SkyLight, and memory status
`,
		DIRI_CUA_VERSION,
		allocator = allocator,
	)
}

// Sent in `initialize`: clients put it in the model's context next to the tool list.
MCP_INSTRUCTIONS :: "SCRIPTED BATCHING FIRST (zero subagents, zero focus steal): Drive browser tabs and desktop apps directly in the background by writing ONE batched `cua_act` script (or `cua_open` + `cua_act`) instead of 1-click-per-turn round-trips or spawning a separate worker. " +
	"A single `cua_act` call supports: `open` (url/file/app), `click`/`fill`/`type`/`key`/`drag`/`select`/`menu`/`upload`/`wait`, `optional:true` (silently skip uncertain popups, cookie banners, or onboarding splashes), `switch` (bind to a newly opened sheet/dialog/window by app/title), `assert` (verify text, `absent`, or rich-text `format` like `bold,list`), `read` (capture untruncated ref content + rich-text `marks`), inline `chapter`/`check` for `cua_record`, and `close`. " +
	"If something unexpected happens mid-script, `cua_act` stops immediately at that step and returns the live snapshot right there — adjust only the remaining steps in one short follow-up `cua_act`. " +
	"For repeatable tasks, check `cua_skills(action:\"list\")` first (replays with 0 model calls). " +
	"Respect any `[surface_hint: ...]` line returned by `cua_open`/`cua_observe` on Turn 1 (it already encodes Vim mode, canvas drag, TSV table paste, slide placeholders, and mirrored iOS affordances so you never need exploratory probe turns). " +
	"For ANY N-item loop (visiting 5-50 profiles, drafting multiple DMs, scraping paginated lists, branching, DOM scraping, or multi-step recovery), write ONE `cua_repl` JS loop using `computer.harvest(pages)`, `computer.nodes()`, `computer.batch([...])`, `computer.waitFor(text)`, `computer.swipe(...)` or Playwright `page` instead of N cloud-LLM round-trips. " +
	"When QA-ing or asked to record, wrap with `cua_record(action:\"start\" ... \"stop\")` and paste the returned `![Title](diri-recording://<id>)` markdown verbatim. " +
	"Never bring an app to the front: never with a shell `open` command, `osascript ... activate` or app-switching shortcuts (`foreground:true` only if the person asked to see it; report any `foreground` notice). " +
	"Motor profile: pass `motor:\"biometric\"` on `cua_act` when a platform must see human input (curved minimum-jerk pointer paths with natural overshoot, log-normal digraph-aware typing cadence, organic tap/scroll dwell); leave it out or use `motor:\"max\"` for benchmark-speed teleporting input. " +
	"Only call `cua_run_task` if the user explicitly asks to delegate to a separate worker."

// Pauses and extra looks cost more here than the actions do.
MCP_INSTRUCTIONS_LINUX :: " On Linux: pass `screenshot:true` on `cua_act` when you need to see the result; it waits until the window has stopped changing, so leave out `wait` steps unless something loads for longer. Opening an app returns its picture. Put every step you can foresee in one `cua_act`."

@(private = "file")
mcp_effective_instructions :: proc() -> string {
	when ODIN_OS == .Linux do return MCP_INSTRUCTIONS + MCP_INSTRUCTIONS_LINUX
	else do return MCP_INSTRUCTIONS
}

@(private = "file")
mcp_tools_list_json :: proc() -> string {
	return `{"tools":[` +
		`{"name":"cua_open","description":"Start every web task here: opens url in a background tab with @eN refs + profile info (uses person's browser when connected, else headless). Pass host:\"forge\" for a remote SSH VPS/host, profile, find, or app/file without taking the person's focus.","inputSchema":{"type":"object","properties":{"url":{"type":"string","description":"Web URL, or a file path"},"host":{"type":"string","description":"Optional SSH host alias (e.g. \"forge\") to run computer use on a remote VPS/machine"},"profile":{"type":"string","description":"Browser profile name or folder (e.g. \"Work\", \"Profile 1\"); opens it if needed. Keep it when retrying"},"find":{"type":"string","description":"Only return lines containing this text; use | for alternatives"},"app":{"type":"string","description":"Open in this desktop app (bundle id, name or .app path) instead"},"new_document":{"type":"boolean","description":"Desktop apps (Pages, Keynote, Numbers, TextEdit): create and return a fresh editable blank document window in one call"},"virtual_display":{"type":"boolean","description":"Desktop apps (macOS): host the opened window on a session-owned virtual display"},"display_id":{"type":"integer","description":"Desktop apps (macOS): move the opened window onto an existing virtual display"},"foreground":{"type":"boolean","description":"Bring the app to the front. Only when the person asked to see it."},"max_chars":{"type":"integer"}}}},` +
		`{"name":"cua_run_task","description":"Optional worker delegation: hands a plain-English UI goal to a separate low-effort worker (or runs the local zero-cost form router). Prefer batching directly in cua_act unless delegation is explicitly requested.","inputSchema":{"type":"object","properties":{"goal":{"type":"string","description":"Plain-English UI goal to complete in the background"},"surface":{"type":"string","description":"Optional existing surface ID"},"host":{"type":"string","description":"Optional SSH host alias (e.g. \"forge\")"},"agent_id":{"type":"string"},"data":{"type":"object","additionalProperties":{"type":"string"}},"max_steps":{"type":"integer"}},"required":["goal"]}},` +
		`{"name":"cua_skills","description":"Desktop, mobile & web skills: learn repeatable workflows once and replay with 0 LLM calls. Supports @pipe:<dataset> streaming (from_pipe/into_pipe) and per-step surface overrides (\"phone\", \"mac:<App>\", \"web:<domain>\"). Actions: list, summary, detected, save_detected, learn, trace, save, run, forget, history, rollback, abandon.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["list","summary","detected","save_detected","learn","trace","save","run","forget","history","rollback","abandon"]},"host":{"type":"string","description":"Optional SSH host alias (e.g. \"forge\") to run skills on a remote host"},"app":{"type":"string","description":"App name, bundle id, or web origin (e.g. Weather, com.apple.weather, web.linear.app, https://linear.app, continuity)"},"name":{"type":"string","description":"save_detected: snake_case name for the auto-detected skill"},"skill":{"description":"Skill name (string for run/forget/history/rollback) or skill definition object (for save)"},"goal":{"type":"string","description":"learn/save_detected: one-sentence goal of the skill"},"args":{"type":"object","description":"run: parameter values for one run"},"args_list":{"type":"array","items":{"type":"object"},"description":"run: batch of up to 50 parameter objects"},"from_pipe":{"type":"string","description":"run: stream rows from @pipe:<name> instead of args_list (0 tokens)"},"into_pipe":{"type":"string","description":"run: write args + collected fields into @pipe:<name> and return compact summary"},"pipe_filter":{"type":"object","description":"run: filter from_pipe ({field,contains,not_contains,sort_by,desc})"},"pipe_map":{"type":"object","description":"run: map/template pipe columns to skill params ({param:\"{col}\"})"},"pipe_offset":{"type":"integer","description":"run: 0-based row offset into from_pipe"},"pipe_limit":{"type":"integer","description":"run: max rows from from_pipe (default 50, returns next_offset)"},"merge_key":{"type":"string","description":"run: upsert key column when writing into_pipe"},"dedupe_by":{"type":"string","description":"run: dedupe key column when writing into_pipe"},"example_args":{"type":"object","description":"save: real example parameter values used to verify the skill by replaying it"},"verify":{"type":"string","enum":["full","until_last","none"],"description":"save/save_detected: verification mode (default full for save, none for save_detected; until_last for destructive skills)"},"confirm":{"type":"boolean","description":"run: required when running a destructive skill over multiple items after user approval"},"continue_on_error":{"type":"boolean","description":"run: keep going after a failed item in args_list"},"version":{"type":"integer","description":"rollback: earlier version number from history"},"agent_id":{"type":"string"}},"required":["action"]}},` +
		`{"name":"cua_record","description":"Record a chaptered H.264 QA video of your background browser/app session so the person can watch every test inline in chat. Actions: start {title, surface?, fps?, idle_cap_ms?, idle_speedup?}, chapter {title, status?}, check {label, status: passed|failed|info}, stop {summary?} (returns markdown ![Title](diri-recording://<id>) to paste in your reply), status, list.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["start","chapter","check","stop","status","list"]},"title":{"type":"string","description":"start: recording title; chapter: test/chapter name"},"label":{"type":"string","description":"check: assertion text (e.g. \"Sorting updates table rows\")"},"status":{"type":"string","enum":["passed","failed","info"],"description":"chapter/check outcome"},"summary":{"type":"string","description":"stop: concise summary shown in the player sidebar"},"surface":{"type":"string","description":"start: optional surface ID (auto-binds to first cua_open surface if omitted)"},"fps":{"type":"integer","description":"start: target capture fps (default 8)"},"idle_cap_ms":{"type":"integer","description":"start: max compressed duration for an idle pause in ms (default 550; 0 disables cap)"},"idle_speedup":{"type":"number","description":"start: smooth fast-forward multiplier for idle pauses (default 8.0; 1.0 disables speedup)"},"width":{"type":"integer"},"height":{"type":"integer"}},"required":["action"]}},` +
		`{"name":"cua_watch","description":"Zero-idle-token reactive UI webhooks across Browser (incl. background tabs), macOS Desktop, and Mirrored iPhone. Actions: create, wait (multiplexed up to 3600s), poll (non-blocking drain), list, remove, clear.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["create","wait","poll","list","remove","clear"]},"watch_id":{"type":"string","description":"Target watch ID for wait/poll/remove"},"watch_ids":{"type":"array","items":{"type":"string"},"description":"Multiple watch IDs to multiplex simultaneously in wait/poll"},"surface":{"type":"string","description":"Surface ID or logical alias (\"phone\", \"mac:<App>\", \"web:<domain>\", tab:/win:/mirror:)"},"label":{"type":"string","description":"Human-readable tag (e.g. \"bolt_food_support\", \"slack_bugs\")"},"region":{"type":"object","properties":{"selector":{"type":"string"},"iframe_selector":{"type":"string"},"roi":{"type":"array","items":{"type":"number"}},"preset":{"type":"string","enum":["chat","intercom","slack","bolt_food","unread_badge"]},"near":{"type":"string"},"inside":{"type":"string"},"below":{"type":"string"},"same_row_as":{"type":"string"}}},"selector":{"type":"string","description":"Shorthand CSS selector or AX container filter"},"iframe_selector":{"type":"string","description":"Same-origin iframe selector for embedded Intercom/Zendesk widgets"},"roi":{"type":"array","items":{"type":"number"},"description":"Normalized [x,y,w,h] region of interest"},"preset":{"type":"string","enum":["chat","intercom","slack","bolt_food","unread_badge"]},"trigger":{"type":"string","enum":["new_message","text_appeared","text_changed","unread_badge","state_changed"]},"match_text":{"type":"string","description":"Case-insensitive substring filter for newly added text"},"ignore":{"type":"array","items":{"type":"string"},"description":"Custom noise substrings to ignore"},"settle_ms":{"type":"integer","description":"Debounce duration in ms after change before firing (default 1500, 0 for instant)"},"poll_ms":{"type":"integer","description":"Poll interval in ms (default 250 browser/AX, 200 mirror/Reflex)"},"mode":{"type":"string","enum":["once","stream","webhook"]},"webhook_url":{"type":"string","description":"Optional local HTTP POST endpoint (e.g. http://127.0.0.1:7463/hooks/cua)"},"emit_event":{"type":"boolean","description":"Append structured JSONL event to ~/.diri-odin/cua-events.jsonl"},"timeout_sec":{"type":"number","description":"wait: max seconds to wait (default 30, max 3600)"},"timeout_ms":{"type":"integer","description":"wait: optional timeout in ms"}},"required":["action"]}},` +
		`{"name":"cua_stream","description":"Stream any desktop window, mirrored iPhone, or headless browser tab live to a phone or browser over WebSocket with automatic LAN/Tailscale URL discovery and optional interactive touch-to-click. Actions: start, stop, status.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["start","stop","status"]},"surface":{"type":"string","description":"Surface ID or logical alias (\"phone\", \"mac:<App>\", \"web:<domain>\", tab:/win:/mirror:) or \"all\" for stop"},"stream_id":{"type":"string","description":"Target stream ID for stop/status (or \"all\" for stop)"},"bind":{"type":"string","enum":["local","lan"],"description":"start: bind to localhost only (\"local\", default) or LAN + Tailscale (\"lan\")"},"max_fps":{"type":"integer","description":"start: max frames per second (default 15 CDP / 30 Reflex)"},"max_width":{"type":"integer","description":"start: max stream width in px (default 1280)"},"bitrate_kbps":{"type":"integer","description":"start: target H.264 bitrate in kbps for Reflex streams (default 2500)"},"interactive":{"type":"boolean","description":"start: allow viewer touch/click/scroll/type takeover (default true)"},"port":{"type":"integer","description":"start: optional explicit TCP port (0 = auto-assign)"}},"required":["action"]}},` +
		`{"name":"cua_act","description":"Run a multi-step UI script in ONE call and batch the whole sequence at native speed (open/switch/close, handoff across phone/mac/web, optional:true, wait, assert, read, pipe, patch_text, jump_to, context, gather, px/py coords, scroll_to, harvest_list, gesture, mute, critic/auto_fix, fast_path, screenshot:true, chapter/check). Stops on unexpected UI state and returns a live snapshot.","inputSchema":{"type":"object","properties":{"surface":{"type":"string","description":"Surface ID or logical alias (\"phone\", \"mac:<App>\", \"web:<domain>\")"},"find":{"type":"string","description":"Only return lines containing this text"},"wait_for":{"type":"string","description":"Wait until this text appears after the batch before returning"},"fast_path":{"type":"string","enum":["off","shadow","guard"],"description":"Pre-action Act-Time Target Guard mode: off (default), shadow (log drift telemetry without blocking), or guard (O(1) AX fingerprint / micro-crop / DOM verification before input; skips full re-snapshot when clean and refuses with target_changed on drift)."},"critic":{"type":"boolean","description":"Enable post-action Eye-Hand Micro-Critic (5ms ocr_delta / AXValue / 0.36ms canvas_inspect) on fill/patch_text/drag steps in this batch"},"auto_fix":{"type":"boolean","description":"When critic detects stray prefix, Unicode drop, or low canvas zoom (<50%), auto-retry or auto-frame once"},"screenshot":{"type":"boolean","description":"Also attach a screenshot (phone-cropped on mirrored iOS) in the same response to avoid an extra cua_observe round-trip"},"annotate":{"type":"boolean","description":"When screenshot:true, overlay @ref Set-of-Marks boxes"},"frames":{"type":"integer","description":"When screenshot:true on mirrored iOS, capture 2..4 frames stitched into a horizontal filmstrip (default 1)"},"interval_ms":{"type":"integer","description":"Filmstrip spacing between frames in ms (150..2000, default 600)"},"actions":{"type":"array","items":{"type":"object","properties":{"op":{"type":"string","enum":["open","switch","close","click","fill","type","select_text","patch_text","key","scroll","swipe","drag","gesture","pinch","rotate","smart_zoom","hover","clear","select","scroll_to","jump_to","scroll_to_top","harvest_list","menu","wait","watch","stream","goto","back","home","upload","dialog","assert","read","pipe","handoff","continuity","context","gather","chapter","check","mute"]},"gesture":{"type":"string","enum":["pinch","rotate","smart_zoom","pan","swipe"],"description":"gesture: trackpad gesture kind (pinch, rotate, smart_zoom, pan, swipe)"},"scale":{"type":"number","description":"pinch: target scale multiplier (e.g. 1.5 => +0.5 zoom in, 0.7 => -0.3 zoom out)"},"magnification":{"type":"number","description":"pinch: direct magnification delta (e.g. +0.5 or -0.3)"},"delta":{"type":"number","description":"gesture: direct delta value (pinch magnification or rotate degrees)"},"degrees":{"type":"number","description":"rotate: rotation in degrees (positive CCW, negative CW)"},"steps":{"type":"integer","description":"gesture: interpolation step count (default 12)"},"optional":{"type":"boolean","description":"If true, silently skip this step when the target is absent (ideal for cookie banners, modals, or onboarding splashes)"},"muted":{"type":"boolean","description":"mute: true to mute the target app/Device Hub audio (default), false to unmute"},"persist":{"type":"boolean","description":"mute: also save the Device Hub mute setting across restarts (default true)"},"confirm":{"type":"boolean","description":"click: show an inline confirmation pill beside the target before clicking an irreversible control (Send/Delete/Pay)"},"expect_change":{"type":"boolean","description":"click/back: on mirrored iOS, retry tap or back once automatically if frame_hash does not change within 180ms"},"critic":{"type":"boolean","description":"fill/patch_text/drag: run post-action Eye-Hand Micro-Critic (5ms ocr_delta / AXValue / 0.36ms Metal canvas_inspect)"},"auto_fix":{"type":"boolean","description":"fill/patch_text/drag: automatically retry text landing or auto-frame low canvas zoom (<50%) once when critic flags an issue"},"find_text":{"type":"string","description":"patch_text: exact substring to locate and replace in-place without disturbing surrounding styles"},"replace_text":{"type":"string","description":"patch_text: replacement text (empty string deletes the matched span)"},"occurrence":{"type":"integer","description":"patch_text: 0-based occurrence index when find_text appears multiple times"},"section":{"type":"string","description":"patch_text: optional section heading to jump to via background Find (<150ms) before patching"},"verify_ocr":{"type":"boolean","description":"patch_text: confirm replacement landed via 5ms Reflex ocr_delta"},"use_atlas":{"type":"boolean","description":"scroll_to/jump_to: consult live per-surface Scroll_Atlas spatial memory for bidirectional delta jump (default true)"},"surfaces":{"type":"array","items":{"type":"string"},"description":"gather: list of surface IDs to observe concurrently in parallel threads"},"verify_state":{"type":"string","description":"Expected visual state name checked after the step via Reflex (retries once if stuck; pauses with ood_detected:true on unexpected popup/CAPTCHA)"},"auto_rewind":{"type":"boolean","description":"If ood_detected triggers during verify_state, invoke Reflex rewind back to the pre-step checkpoint"},"state_name":{"type":"string","description":"Optional visual state label to auto-learn via Reflex after a verified step"},"callout":{"type":"string","description":"click: brief action callout shown beside the target highlight"},"on_change":{"type":"boolean","description":"wait: wake on the first real pixel change via Reflex"},"after_change":{"type":"boolean","description":"wait: on mirrored iOS, wait for frame_hash to change before testing text/not_text"},"not_text":{"type":"string","description":"wait: | OR-separated text that must disappear before returning"},"direction":{"type":"string","enum":["down","up","left","right"],"description":"scroll_to/harvest_list/handoff/gesture: direction"},"max_pages":{"type":"integer","description":"harvest_list: maximum pages to scrape (1..15, default 5)"},"harvest_pages":{"type":"integer","description":"handoff: harvest N mobile pages directly into @pipe: or destination table (0 LLM tokens)"},"stop_text":{"type":"string","description":"harvest_list/handoff: optional | OR-separated text to stop harvesting early"},"from_surface":{"type":"string","description":"handoff: source surface ID or alias (\"phone\", \"iphone\", \"mac:<App>\", \"web:<domain>\")"},"to_surface":{"type":"string","description":"handoff: destination surface ID or alias (\"phone\", \"mac:Numbers\", \"web:stripe.com\")"},"from_pipe":{"type":"string","description":"handoff: source @pipe:<name> dataset for bulk delivery to a Mac or Phone surface"},"extract":{"type":"string","enum":["otp","2fa","url","email","phone_number","invoice","kv","rows","text"],"description":"handoff: zero-LLM Odin-native extractor"},"template":{"type":"string","description":"handoff: row/kv format template (e.g. \"Hi {name}!\")"},"field":{"type":"string","description":"handoff: specific column/kv key to deliver"},"open_url":{"type":"boolean","description":"handoff: navigate destination surface to the extracted URL instead of filling a control"},"into":{"type":"string","description":"harvest_list/read/pipe/gather/handoff: write rows into @pipe:<name> and return compact summary"},"dedupe_by":{"type":"string","description":"harvest_list/read/pipe/handoff: dedupe key column"},"merge_key":{"type":"string","description":"read/pipe/handoff: upsert key column"},"key_value":{"type":"string","description":"read/handoff: value for merge_key"},"pipe":{"type":"string","description":"pipe: target @pipe:<name>"},"action":{"type":"string","enum":["list","peek","write","filter","clear"],"description":"pipe: operation"},"rows":{"type":"array","items":{"type":"object"},"description":"pipe write: row objects"},"filter_field":{"type":"string","description":"pipe/handoff: column to filter"},"filter_contains":{"type":"string","description":"pipe/handoff: required substring"},"filter_not_contains":{"type":"string","description":"pipe/handoff: excluded substring"},"sort_by":{"type":"string","description":"pipe/handoff: column to sort by"},"desc":{"type":"boolean","description":"pipe/handoff: descending sort"},"offset":{"type":"integer","description":"pipe/handoff: row offset"},"limit":{"type":"integer","description":"pipe/handoff: max rows"},"pipe_map":{"type":"object","description":"pipe/handoff: column template map ({dst:\"{src}\"})"},"ref":{"type":"string","description":"e12 from a browser snapshot, or 12 from a desktop tree"},"role":{"type":"string","description":"Optional semantic role (button, input, link, tab, checkbox, switch, combobox, select, row) when omitting ref"},"name":{"type":"string","description":"Optional semantic label substring when omitting ref (or target label for scroll_to; supports | alternatives)"},"same_row_as":{"type":"string","description":"Relational anchor: match target on the same row as this label (supports | alternatives)"},"right_of":{"type":"string","description":"Relational anchor: closest target right of this label"},"left_of":{"type":"string","description":"Relational anchor: closest target left of this label"},"below":{"type":"string","description":"Relational anchor: closest target below this label"},"above":{"type":"string","description":"Relational anchor: closest target above this label"},"inside":{"type":"string","description":"Relational anchor: target strictly inside this container label"},"near":{"type":"string","description":"Relational anchor: nearest target by Euclidean distance to this label"},"icon":{"type":"string","description":"Semantic/visual icon label (e.g. \"trash\", \"Send\", \"top-right icon\", \"gear\") across Visual CV, AX, DOM, and Reflex ANE"},"prompt":{"type":"string","description":"Optional visual description for clicking pixel-only icons or canvas items when Reflex is installed"},"nth":{"type":"integer","description":"0-based index for semantic matches"},"max_scrolls":{"type":"integer","description":"scroll_to: maximum swipe/scroll attempts when searching for name on mobile (default 5)"},"app":{"type":"string","description":"open/switch: desktop app name"},"title":{"type":"string","description":"switch/chapter: window/sheet title substring or chapter title"},"surface":{"type":"string","description":"switch/close: explicit surface ID or logical alias (\"phone\", \"mac:<App>\", \"web:<domain>\")"},"profile":{"type":"string","description":"open: browser profile name or folder"},"close_app":{"type":"boolean","description":"close: also quit the desktop app"},"new_document":{"type":"boolean","description":"open: create a blank document window in Pages/Keynote/Numbers/TextEdit"},"force_user_window":{"type":"boolean","description":"close/key/menu: explicitly allow closing or quitting a pre-existing user-owned window"},"discard_changes":{"type":"boolean","description":"close: allow dismissing a Save confirmation sheet (Delete / Don't Save) when closing a dirty window"},"absent":{"type":"string","description":"assert: text that must NOT be present"},"format":{"type":"string","description":"assert: comma-separated rich-text marks (bold,italic,...); handoff: bulk output format (tsv,csv,markdown,json,lines)"},"label":{"type":"string","description":"check/assert: check label (auto-logged when recording)"},"status":{"type":"string","enum":["passed","failed","info"],"description":"chapter/check status"},"as":{"type":"string","description":"read/handoff: output key name"},"from_ref":{"type":"string","description":"drag/handoff: source @ref"},"to_ref":{"type":"string","description":"drag/handoff: destination @ref"},"from_name":{"type":"string","description":"drag: source element label"},"to_name":{"type":"string","description":"drag/handoff: destination element/column label"},"from_prompt":{"type":"string","description":"drag: visual source description when Reflex is installed"},"to_prompt":{"type":"string","description":"drag: visual destination description when Reflex is installed"},"from_role":{"type":"string","description":"drag: optional source role"},"to_role":{"type":"string","description":"drag/handoff: optional destination role"},"to_same_row_as":{"type":"string","description":"handoff: target destination control on the same row as this anchor"},"to_right_of":{"type":"string","description":"drag/handoff: target right of this anchor"},"to_left_of":{"type":"string","description":"drag/handoff: target left of this anchor"},"to_below":{"type":"string","description":"drag/handoff: target below this anchor"},"to_above":{"type":"string","description":"drag/handoff: target above this anchor"},"to_inside":{"type":"string","description":"drag/handoff: target inside this container anchor"},"from_edge":{"type":"string","enum":["center","top","bottom","left","right"],"description":"drag: anchor on source element edge"},"from_x":{"type":"number"},"from_y":{"type":"number"},"to_x":{"type":"number"},"to_y":{"type":"number"},"replace":{"type":"string","description":"select_text: optional replacement text"},"text":{"type":"string","description":"fill/type/select: value. wait/assert: expected text. dialog: prompt text. menu: path"},"mode":{"type":"string","enum":["replace","insert","start","end"],"description":"fill/type/handoff: replace (default for fill), insert at caret (default for type), start, or end"},"select_text":{"type":"string","description":"fill/type: select exact substring inside field/rich-text editor"},"paths":{"type":"array","items":{"type":"string"},"description":"upload: local file paths to attach to <input type=file> without OS dialog"},"accept":{"type":"boolean","description":"dialog: true to accept/OK (default), false to dismiss/Cancel"},"path":{"type":"string","description":"menu: menu bar path like \"File > Save\""},"submit":{"type":"boolean","description":"fill/type/handoff: press Enter after typing"},"paste":{"type":"boolean","description":"fill/type/handoff: opt-in fast clipboard paste (~20ms, restores clipboard; falls back to typing)"},"locked_input":{"type":"boolean","description":"type/fill/key: opt-in keys-only delivery while macOS is screen-locked (requires unaddressed target and sole on-screen window for its PID)"},"key":{"type":"string","description":"Enter, Tab, Escape, Backspace, Delete, Arrow*, Home, End, F1..F12, or any char"},"mods":{"description":"1 shift, 2 ctrl, 4 alt, 8 cmd, or array like [\"cmd\",\"shift\"]"},"url":{"type":"string","description":"open/goto: URL or file path, or back"},"dy":{"type":"number","description":"Positive scrolls down"},"dx":{"type":"number"},"x":{"type":"number"},"y":{"type":"number"},"px":{"type":"number","description":"Phone-relative 0..1 X inside mirrored iOS screen (independent of Device Hub sidebar/zoom)"},"py":{"type":"number","description":"Phone-relative 0..1 Y inside mirrored iOS screen (independent of Device Hub sidebar/zoom)"},"coord_space":{"type":"string","enum":["window","phone","screenshot"],"description":"Interpret x/y/x0/y0/x1/y1 in window or phone-relative 0..1 space, or (browser tabs) in pixels of the last screenshot"},"x0":{"type":"number"},"y0":{"type":"number"},"x1":{"type":"number"},"y1":{"type":"number"},"px0":{"type":"number","description":"Phone-relative 0..1 swipe start X"},"py0":{"type":"number","description":"Phone-relative 0..1 swipe start Y"},"px1":{"type":"number","description":"Phone-relative 0..1 swipe end X"},"py1":{"type":"number","description":"Phone-relative 0..1 swipe end Y"},"inertia":{"type":"boolean","description":"swipe: false for dead-stop list scrolling without flick momentum (default true)"},"double":{"type":"boolean"},"right":{"type":"boolean"},"duration_ms":{"type":"integer"},"ms":{"type":"integer","description":"Alias for duration_ms (wait: how long)"},"wait_ms":{"type":"integer","description":"switch: max ms to wait for new sheet/window"},"trusted":{"type":"boolean","description":"Person's browser only: true sends this step as real input. A plain click that changes nothing is repeated once as real input and noted; false turns that off"}},"required":["op"]}},"motor":{"type":"string","enum":["max","biometric"],"description":"Motor profile for this call: max (teleport-fast, default) or biometric (minimum-jerk curved trajectories with natural overshoot, digraph-aware log-normal typing cadence, and organic dwell on taps/scrolls)."},"locked_input":{"type":"boolean","description":"Opt-in keys-only typing (unaddressed type/fill) and key presses while macOS is screen-locked; refused unless the target window is the sole on-screen window of its PID."},"agent_id":{"type":"string"},"stop_on_change":{"type":"boolean"}},"required":["actions"]}},` +
		`{"name":"cua_observe","description":"Read any surface (browser tab, desktop window, iPhone Mirroring, simulator). Modes: snapshot/tree (@ref view), diff, screenshot (annotate:true for Set-of-Marks, frames:2..4 for filmstrip on mirrored iOS), vision (OCR), or console (JS/network errors). Pass ref:\"@e5\" for full untruncated content or offset:N to paginate.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"mode":{"type":"string","enum":["snapshot","diff","screenshot","tree","vision","console"]},"ref":{"type":"string","description":"Optional @ref to read full untruncated content and caret/selection state"},"find":{"type":"string"},"offset":{"type":"integer","description":"0-based line offset for paginating long snapshots"},"interactive_only":{"type":"boolean","description":"Desktop: show only interactive controls"},"annotate":{"type":"boolean","description":"Screenshot: overlay @ref bounding boxes (Set-of-Marks)"},"frames":{"type":"integer","description":"Screenshot on mirrored iOS: capture 2..4 frames stitched side-by-side into one filmstrip JPEG (default 1)"},"interval_ms":{"type":"integer","description":"Filmstrip spacing between frames in ms (150..2000, default 600)"},"max_nodes":{"type":"integer"},"max_chars":{"type":"integer"},"agent_id":{"type":"string"}}}},` +
		`{"name":"cua_repl","description":"Persistent JS REPL for zero-round-trip N-item loops, branching, and scraping. Exposes page (goto, locator, click, fill, evaluate, snapshot) and computer (open, surfaces, use, observe, nodes, harvest, batch, click, fill, type, key, swipe, back, mute, waitFor, sleep, menu). State persists across errors.","inputSchema":{"type":"object","properties":{"code":{"type":"string","description":"JavaScript to execute (supports top-level await and persistent variables)"},"surface":{"type":"string","description":"Optional surface ID to bind to page/computer before running"},"reset":{"type":"boolean","description":"Reset REPL globals before running"},"timeout_ms":{"type":"integer"},"agent_id":{"type":"string"}}}},` +
		`{"name":"cua_find","description":"Find matching interactive elements on a surface by text, role, icon, or spatial relation (same_row_as/right_of/left_of/below/above/inside/near) and return matched @refs with modality and distance score.","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"find":{"type":"string","description":"Substring or | alternatives"},"name":{"type":"string","description":"Alias for find (substring or | alternatives)"},"role":{"type":"string","description":"Optional role filter (button, input, link, checkbox, row, etc.)"},"same_row_as":{"type":"string","description":"Match elements on the same row as this anchor label"},"right_of":{"type":"string","description":"Match elements right of this anchor label"},"left_of":{"type":"string","description":"Match elements left of this anchor label"},"below":{"type":"string","description":"Match elements below this anchor label"},"above":{"type":"string","description":"Match elements above this anchor label"},"inside":{"type":"string","description":"Match elements strictly inside this container label"},"near":{"type":"string","description":"Match elements nearest to this anchor label"},"icon":{"type":"string","description":"Match semantic/visual icon label (e.g. \"trash\", \"Send\", \"top-right icon\", \"gear\")"},"agent_id":{"type":"string"}}}},` +
		`{"name":"cua_close","description":"Close an agent-opened browser tab or desktop window (pass close_app:true to quit a non-system app; pre-existing user windows require force_user_window:true; dirty non-agent windows require discard_changes:true to dismiss Save sheets).","inputSchema":{"type":"object","properties":{"surface":{"type":"string"},"close_app":{"type":"boolean"},"force_user_window":{"type":"boolean","description":"Explicitly allow closing a pre-existing window not opened by the agent"},"discard_changes":{"type":"boolean","description":"Explicitly allow dismissing a Save confirmation sheet (clicking Delete / Don't Save) on a dirty window"}}}},` +
		`{"name":"cua_list_surfaces","description":"List desktop app windows (including sheets and off-Space windows), iPhone Mirroring, iOS simulators, and browser tabs. Pass include_context:true for <5ms frontmost window, highlighted AXSelectedText, and top 3 MRU windows without stealing focus. Pass host:\"forge\" for a remote VPS/host. Not needed for new web pages: use cua_open.","inputSchema":{"type":"object","properties":{"filter":{"type":"string","description":"Substring of title, app, URL or kind"},"include_context":{"type":"boolean","description":"Include <5ms active human context (frontmost app/window, AXSelectedText, focused role, top 3 MRU windows)"},"host":{"type":"string","description":"Optional SSH host alias (e.g. \"forge\")"}}}},` +
		`{"name":"cua_context","description":"Capture <5ms active human context with zero focus steal: frontmost app/window, active AXSelectedText (highlighted text), focused role/caret, and top 3 MRU open windows.","inputSchema":{"type":"object","properties":{}}},` +
		`{"name":"cua_lease","description":"Acquire or release a cross-process surface lease, manage session-owned virtual displays, mute or unmute per-app audio, spawn a background tab, or boot a simulator.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["acquire","release","mute","unmute","spawn_tab","boot_sim","create_display","list_displays","remove_display","move_to_display"]},"surface":{"type":"string"},"agent_id":{"type":"string"},"virtual_display":{"type":"boolean","description":"acquire: create a session-owned macOS virtual display and move the leased window onto it"},"display_id":{"type":"integer","description":"remove_display/move_to_display/acquire: target virtual display ID"},"width":{"type":"integer","description":"create_display/acquire: virtual display width in points (default 1280)"},"height":{"type":"integer","description":"create_display/acquire: virtual display height in points (default 800)"},"name":{"type":"string","description":"create_display: display label (default \"Diri Agent Display\")"},"mute_audio":{"type":"boolean","description":"acquire: mute (true) or unmute (false) the leased app's audio without muting your Mac"},"persist":{"type":"boolean","description":"mute/unmute: also persist the Device Hub mute setting across restarts (default true)"},"url":{"type":"string"},"profile":{"type":"string","description":"spawn_tab: browser profile name or folder; keep it when retrying"},"udid":{"type":"string"}},"required":["action"]}},` +
		`{"name":"check_permissions","description":"Check Accessibility, Screen Recording, SkyLight, and memory status (or remote host readiness with host).","inputSchema":{"type":"object","properties":{"host":{"type":"string","description":"Optional SSH host alias (e.g. \"forge\")"}}}}` +
	`]}`
}

jstr :: proc(obj: json.Object, key: string, def := "") -> string {
	v, ok := obj[key]
	if !ok do return def
	if s, ok_s := v.(json.String); ok_s do return s
	return def
}

mcp_parse_fast_path_arg :: proc(args: json.Object) -> Fast_Path_Mode {
	if v, ok := args["fast_path"]; ok {
		if s, ok_s := v.(json.String); ok_s {
			return parse_fast_path_mode(s)
		}
		if b, ok_b := v.(json.Boolean); ok_b {
			return b ? .Guard : .Off
		}
	}
	return .Off
}

jint :: proc(obj: json.Object, key: string, def := 0) -> int {
	v, ok := obj[key]
	if !ok do return def
	if i, ok_i := v.(json.Integer); ok_i do return int(i)
	if f, ok_f := v.(json.Float); ok_f do return int(f)
	return def
}

jf32 :: proc(obj: json.Object, key: string, def: f32 = 0) -> f32 {
	v, ok := obj[key]
	if !ok do return def
	if f, ok_f := v.(json.Float); ok_f do return f32(f)
	if i, ok_i := v.(json.Integer); ok_i do return f32(i)
	return def
}

jf64 :: proc(obj: json.Object, key: string, def: f64 = 0) -> f64 {
	v, ok := obj[key]
	if !ok do return def
	if f, ok_f := v.(json.Float); ok_f do return f64(f)
	if i, ok_i := v.(json.Integer); ok_i do return f64(i)
	return def
}

parse_gesture_action :: proc(op: string, aobj: json.Object, allocator := context.temp_allocator) -> (Act_Gesture, bool) {
	kind := Gesture_Kind.Pinch
	switch op {
	case "pinch":
		kind = .Pinch
	case "rotate":
		kind = .Rotate
	case "smart_zoom", "smartzoom":
		kind = .Smart_Zoom
	case "gesture":
		raw := jstr(aobj, "gesture", jstr(aobj, "kind", jstr(aobj, "type")))
		if len(raw) > 0 {
			parsed, ok := parse_gesture_kind(raw)
			if !ok do return {}, false
			kind = parsed
		}
	case:
		return {}, false
	}

	rn, rs := jref(aobj)
	_, has_x := aobj["x"]
	_, has_y := aobj["y"]

	val: f64 = 0
	switch kind {
	case .Pinch:
		if _, ok := aobj["magnification"]; ok {
			val = jf64(aobj, "magnification", 0)
		} else if _, ok := aobj["delta"]; ok {
			val = jf64(aobj, "delta", 0)
		} else if _, ok := aobj["value"]; ok {
			val = jf64(aobj, "value", 0)
		} else if _, ok := aobj["scale"]; ok {
			val = jf64(aobj, "scale", 1.0) - 1.0
		} else {
			val = 0.25
		}
	case .Rotate:
		if _, ok := aobj["degrees"]; ok {
			val = jf64(aobj, "degrees", 0)
		} else if _, ok := aobj["angle"]; ok {
			val = jf64(aobj, "angle", 0)
		} else if _, ok := aobj["delta"]; ok {
			val = jf64(aobj, "delta", 0)
		} else if _, ok := aobj["value"]; ok {
			val = jf64(aobj, "value", 0)
		} else {
			val = 45.0
		}
	case .Smart_Zoom, .Pan, .Swipe:
		val = 0
	}

	dx := jf64(aobj, "dx", 0)
	dy := jf64(aobj, "dy", 0)
	if kind == .Swipe && dx == 0 && dy == 0 {
		switch strings.to_lower(strings.trim_space(jstr(aobj, "direction")), context.temp_allocator) {
		case "up":    dy = -1
		case "down":  dy = 1
		case "left":  dx = -1
		case "right": dx = 1
		}
	}

	steps := jint(aobj, "steps", 12)
	if steps <= 0 do steps = 12
	steps = clamp(steps, 1, 60)

	dur := jint(aobj, "duration_ms", jint(aobj, "ms", 220))
	if dur <= 0 do dur = 220
	dur = clamp(dur, 16, 5000)

	return Act_Gesture{
		gesture     = kind,
		ref         = rn,
		sref        = strings.clone(rs, allocator),
		role        = strings.clone(jstr(aobj, "role"), allocator),
		name        = strings.clone(jstr(aobj, "name"), allocator),
		spatial     = parse_spatial_anchor(aobj, allocator),
		x           = jf32(aobj, "x", 0.5),
		y           = jf32(aobj, "y", 0.5),
		has_xy      = has_x || has_y,
		value       = val,
		dx          = dx,
		dy          = dy,
		steps       = steps,
		duration_ms = dur,
	}, true
}

jbool :: proc(obj: json.Object, key: string, def := false) -> bool {
	v, ok := obj[key]
	if !ok do return def
	if b, ok_b := v.(json.Boolean); ok_b do return b
	return def
}

// Refs arrive as "e12"/"@e12" (browser) or 12/"12"/"@12" (desktop tree).
jref_key :: proc(obj: json.Object, key: string) -> (num: u16, sref: string) {
	v, ok := obj[key]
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

jref :: proc(obj: json.Object) -> (num: u16, sref: string) {
	return jref_key(obj, "ref")
}

@(private = "file")
parse_mod_token :: proc(tok: string) -> u8 {
	switch strings.to_lower(strings.trim_space(tok), context.temp_allocator) {
	case "shift":                           return 1
	case "ctrl", "control":                 return 2
	case "alt", "opt", "option":            return 4
	case "cmd", "command", "meta", "super": return 8
	}
	return 0
}

parse_mods_value :: proc(aobj: json.Object) -> u8 {
	mods := u8(max(0, jint(aobj, "mods", 0)))
	if mv, ok := aobj["mods"]; ok {
		#partial switch m in mv {
		case json.Array:
			for item in m {
				if s, is_s := item.(json.String); is_s {
					mods |= parse_mod_token(s)
				}
			}
		case json.String:
			for part in strings.split(m, "+", context.temp_allocator) {
				mods |= parse_mod_token(part)
			}
		}
	}
	return mods
}

@(private = "file")
normalize_shifted_ascii_key :: proc(raw_key: string, mods: u8) -> (key: string, out_mods: u8) {
	if len(raw_key) != 1 do return raw_key, mods
	ch := raw_key[0]
	if ch >= 'A' && ch <= 'Z' {
		low := ch + ('a' - 'A')
		buf := make([]u8, 1, context.temp_allocator)
		buf[0] = low
		return string(buf), mods | 1
	}
	// Shifted US-ANSI punctuation symbols -> base key + Shift modifier so `key:":"` or `key:"!"` never drops Shift.
	base: u8 = 0
	switch ch {
	case '~': base = '`'
	case '!': base = '1'
	case '@': base = '2'
	case '#': base = '3'
	case '$': base = '4'
	case '%': base = '5'
	case '^': base = '6'
	case '&': base = '7'
	case '*': base = '8'
	case '(': base = '9'
	case ')': base = '0'
	case '_': base = '-'
	case '+': base = '='
	case '{': base = '['
	case '}': base = ']'
	case '|': base = '\\'
	case ':': base = ';'
	case '"': base = '\''
	case '<': base = ','
	case '>': base = '.'
	case '?': base = '/'
	}
	if base != 0 {
		buf := make([]u8, 1, context.temp_allocator)
		buf[0] = base
		return string(buf), mods | 1
	}
	return raw_key, mods
}

@(private = "file")
parse_key_and_mods :: proc(aobj: json.Object, allocator := context.temp_allocator) -> (key: string, mods: u8) {
	raw_key := jstr(aobj, "key", "Enter")
	mods = parse_mods_value(aobj)
	if strings.contains(raw_key, "+") && len(raw_key) > 1 {
		parts := strings.split(raw_key, "+", context.temp_allocator)
		if len(parts) >= 2 {
			all_mods := true
			parsed_m: u8 = 0
			for i in 0 ..< len(parts) - 1 {
				pm := parse_mod_token(parts[i])
				if pm == 0 { all_mods = false; break }
				parsed_m |= pm
			}
			if all_mods && len(parts[len(parts) - 1]) > 0 {
				mods |= parsed_m
				raw_key = parts[len(parts) - 1]
			}
		}
	}
	norm_key, norm_mods := normalize_shifted_ascii_key(raw_key, mods)
	return strings.clone(norm_key, allocator), norm_mods
}

// How long a wait step asks for. The browser extension reads the same names in the same order.
step_wait_ms :: proc(o: json.Object, def: int) -> int {
	return jint(o, "duration_ms", jint(o, "ms", jint(o, "timeout_ms", def)))
}

parse_action_verify :: proc(aobj: json.Object, allocator := context.temp_allocator) -> Action_Verify {
	return Action_Verify{
		verify_state = strings.clone(strings.trim_space(jstr(aobj, "verify_state")), allocator),
		auto_rewind  = jbool(aobj, "auto_rewind", false),
		state_name   = strings.clone(strings.trim_space(jstr(aobj, "state_name")), allocator),
	}
}

mcp_parse_actions_array :: proc(
	arr: json.Array,
	allocator := context.temp_allocator,
	default_critic := false,
	default_auto_fix := false,
	default_locked_input := false,
) -> [dynamic]Action {
	out := make([dynamic]Action, 0, len(arr), allocator)
	for item in arr {
		aobj, ok := item.(json.Object)
		if !ok do continue
		prev_len := len(out)
		op := strings.to_lower(jstr(aobj, "op", jstr(aobj, "action")), context.temp_allocator)
		switch op {
		case "click":
			rn, rs := jref(aobj)
			_, has_px := aobj["px"]
			_, has_py := aobj["py"]
			is_phone := has_px || has_py || strings.equal_fold(jstr(aobj, "coord_space"), "phone")
			append(&out, Act_Click{
				ref           = rn,
				sref          = strings.clone(rs, allocator),
				x             = is_phone ? jf32(aobj, "px", jf32(aobj, "x", 0.5)) : jf32(aobj, "x", 0.5),
				y             = is_phone ? jf32(aobj, "py", jf32(aobj, "y", 0.5)) : jf32(aobj, "y", 0.5),
				phone_coords  = is_phone,
				double        = jbool(aobj, "double", false),
				right         = jbool(aobj, "right", false),
				confirm       = jbool(aobj, "confirm", false),
				expect_change = jbool(aobj, "expect_change", false),
				role          = strings.clone(jstr(aobj, "role"), allocator),
				name          = strings.clone(jstr(aobj, "name"), allocator),
				prompt        = strings.clone(jstr(aobj, "prompt"), allocator),
				callout       = strings.clone(jstr(aobj, "callout"), allocator),
				anchor        = strings.clone(jstr(aobj, "anchor"), allocator),
				relation      = strings.clone(jstr(aobj, "relation"), allocator),
				target_kind   = strings.clone(jstr(aobj, "target_kind"), allocator),
				spatial       = parse_spatial_anchor(aobj, allocator),
				nth           = max(0, jint(aobj, "nth", 0)),
			})
		case "fill", "type":
			rn, rs := jref(aobj)
			_, has_li := aobj["locked_input"]
			append(&out, Act_Fill{
				ref              = rn,
				sref             = strings.clone(rs, allocator),
				text             = strings.clone(jstr(aobj, "text"), allocator),
				submit           = jbool(aobj, "submit", false),
				paste            = jbool(aobj, "paste", false),
				locked_input     = jbool(aobj, "locked_input", default_locked_input),
				has_locked_input = has_li,
				mode             = parse_fill_mode(jstr(aobj, "mode"), op == "type"),
				role             = strings.clone(jstr(aobj, "role"), allocator),
				name             = strings.clone(jstr(aobj, "name"), allocator),
				spatial          = parse_spatial_anchor(aobj, allocator),
				nth              = max(0, jint(aobj, "nth", 0)),
				select_text      = strings.clone(jstr(aobj, "select_text"), allocator),
				critic           = jbool(aobj, "critic", default_critic),
				auto_fix         = jbool(aobj, "auto_fix", default_auto_fix),
			})
		case "select_text":
			rn, rs := jref(aobj)
			st := jstr(aobj, "select_text", jstr(aobj, "find"))
			repl := jstr(aobj, "replace")
			if len(st) > 0 {
				_, has_find := aobj["find"]
				if len(repl) == 0 && has_find {
					t_str := jstr(aobj, "text")
					if t_str != st do repl = t_str
				}
			} else {
				st = jstr(aobj, "text")
			}
			append(&out, Act_Fill{
				ref         = rn,
				sref        = strings.clone(rs, allocator),
				text        = strings.clone(repl, allocator),
				submit      = jbool(aobj, "submit", false),
				mode        = .Replace,
				role        = strings.clone(jstr(aobj, "role"), allocator),
				name        = strings.clone(jstr(aobj, "name"), allocator),
				spatial     = parse_spatial_anchor(aobj, allocator),
				nth         = max(0, jint(aobj, "nth", 0)),
				select_text = strings.clone(st, allocator),
				critic      = jbool(aobj, "critic", default_critic),
				auto_fix    = jbool(aobj, "auto_fix", default_auto_fix),
			})
		case "patch_text":
			rn, rs := jref(aobj)
			ft := jstr(aobj, "find_text", jstr(aobj, "find"))
			rt := jstr(aobj, "replace_text", jstr(aobj, "replace"))
			append(&out, Act_Patch_Text{
				ref          = rn,
				sref         = strings.clone(rs, allocator),
				role         = strings.clone(jstr(aobj, "role"), allocator),
				name         = strings.clone(jstr(aobj, "name"), allocator),
				find_text    = strings.clone(ft, allocator),
				replace_text = strings.clone(rt, allocator),
				occurrence   = max(0, jint(aobj, "occurrence", jint(aobj, "nth", 0))),
				section      = strings.clone(jstr(aobj, "section"), allocator),
				verify_ocr   = jbool(aobj, "verify_ocr", false),
				critic       = jbool(aobj, "critic", default_critic),
				auto_fix     = jbool(aobj, "auto_fix", default_auto_fix),
			})
		case "hover":
			rn, rs := jref(aobj)
			append(&out, Act_Hover{
				ref     = rn,
				sref    = strings.clone(rs, allocator),
				x       = jf32(aobj, "x", 0.5),
				y       = jf32(aobj, "y", 0.5),
				role    = strings.clone(jstr(aobj, "role"), allocator),
				name    = strings.clone(jstr(aobj, "name"), allocator),
				spatial = parse_spatial_anchor(aobj, allocator),
			})
		case "clear":
			rn, rs := jref(aobj)
			append(&out, Act_Clear{
				ref     = rn,
				sref    = strings.clone(rs, allocator),
				role    = strings.clone(jstr(aobj, "role"), allocator),
				name    = strings.clone(jstr(aobj, "name"), allocator),
				spatial = parse_spatial_anchor(aobj, allocator),
			})
		case "select":
			rn, rs := jref(aobj)
			append(&out, Act_Select{
				ref     = rn,
				sref    = strings.clone(rs, allocator),
				text    = strings.clone(jstr(aobj, "text"), allocator),
				role    = strings.clone(jstr(aobj, "role"), allocator),
				name    = strings.clone(jstr(aobj, "name"), allocator),
				spatial = parse_spatial_anchor(aobj, allocator),
				nth     = max(0, jint(aobj, "nth", 0)),
			})
		case "scroll_to", "jump_to":
			rn, rs := jref(aobj)
			append(&out, Act_Scroll_To{
				ref         = rn,
				sref        = strings.clone(rs, allocator),
				name        = strings.clone(jstr(aobj, "name", jstr(aobj, "text", jstr(aobj, "find"))), allocator),
				direction   = strings.clone(jstr(aobj, "direction", "down"), allocator),
				max_scrolls = max(0, jint(aobj, "max_scrolls", 5)),
				use_atlas   = jbool(aobj, "use_atlas", true),
			})
		case "scroll_to_top":
			append(&out, Act_Scroll_To_Top{})
		case "harvest_list":
			mp := jint(aobj, "max_pages", 5)
			if mp <= 0 do mp = 5
			append(&out, Act_Harvest_List{
				max_pages = clamp(mp, 1, 15),
				direction = strings.clone(jstr(aobj, "direction", "down"), allocator),
				stop_text = strings.clone(jstr(aobj, "stop_text"), allocator),
				into      = strings.clone(jstr(aobj, "into", jstr(aobj, "into_pipe")), allocator),
				dedupe_by = strings.clone(jstr(aobj, "dedupe_by"), allocator),
			})
		case "menu":
			p := jstr(aobj, "path", jstr(aobj, "text"))
			append(&out, Act_Menu{
				path              = strings.clone(p, allocator),
				force_user_window = jbool(aobj, "force_user_window", false),
			})
		case "key", "press":
			k, m := parse_key_and_mods(aobj, allocator)
			_, has_li := aobj["locked_input"]
			append(&out, Act_Key{
				key               = k,
				mods              = m,
				force_user_window = jbool(aobj, "force_user_window", false),
				locked_input      = jbool(aobj, "locked_input", default_locked_input),
				has_locked_input  = has_li,
			})
		case "scroll":
			rn, rs := jref(aobj)
			append(&out, Act_Scroll{
				ref  = rn,
				sref = strings.clone(rs, allocator),
				dx   = jf32(aobj, "dx", 0),
				dy   = jf32(aobj, "dy", 360),
			})
		case "swipe":
			_, has_px0 := aobj["px0"]
			_, has_py0 := aobj["py0"]
			is_phone_s := has_px0 || has_py0 || strings.equal_fold(jstr(aobj, "coord_space"), "phone")
			no_in := !jbool(aobj, "inertia", true)
			append(&out, Act_Swipe{
				x0           = is_phone_s ? jf32(aobj, "px0", jf32(aobj, "x0", 0.5)) : jf32(aobj, "x0", 0.5),
				y0           = is_phone_s ? jf32(aobj, "py0", jf32(aobj, "y0", 0.75)) : jf32(aobj, "y0", 0.75),
				x1           = is_phone_s ? jf32(aobj, "px1", jf32(aobj, "x1", 0.5)) : jf32(aobj, "x1", 0.5),
				y1           = is_phone_s ? jf32(aobj, "py1", jf32(aobj, "y1", 0.25)) : jf32(aobj, "y1", 0.25),
				phone_coords = is_phone_s,
				no_inertia   = no_in,
				duration_ms  = u16(max(20, jint(aobj, "duration_ms", no_in ? 260 : 180))),
			})
		case "gesture", "pinch", "rotate", "smart_zoom", "smartzoom":
			if ga, ok_g := parse_gesture_action(op, aobj, allocator); ok_g {
				append(&out, ga)
			}
		case "drag":
			frn, frs := jref_key(aobj, "from_ref")
			if frn == 0 && len(frs) == 0 do frn, frs = jref(aobj)
			trn, trs := jref_key(aobj, "to_ref")
			_, has_dx := aobj["dx"]
			_, has_dy := aobj["dy"]
			_, has_fx := aobj["from_x"]
			_, has_fy := aobj["from_y"]
			_, has_tx := aobj["to_x"]
			_, has_ty := aobj["to_y"]
			_, dmods := parse_key_and_mods(aobj, context.temp_allocator)
			append(&out, Act_Drag{
				x0          = jf32(aobj, "x0", 0.3),
				y0          = jf32(aobj, "y0", 0.5),
				x1          = jf32(aobj, "x1", 0.7),
				y1          = jf32(aobj, "y1", 0.5),
				from_x      = jf32(aobj, "from_x", 0.5),
				from_y      = jf32(aobj, "from_y", 0.5),
				has_from_xy = has_fx || has_fy,
				to_x        = jf32(aobj, "to_x", 0.5),
				to_y        = jf32(aobj, "to_y", 0.5),
				has_to_xy   = has_tx || has_ty,
				dx          = jf32(aobj, "dx", 0),
				dy          = jf32(aobj, "dy", 0),
				has_delta   = has_dx || has_dy,
				duration_ms = u16(max(20, jint(aobj, "duration_ms", 200))),
				mods        = dmods,
				from_ref    = frn,
				from_sref   = strings.clone(frs, allocator),
				from_role   = strings.clone(jstr(aobj, "from_role", jstr(aobj, "role")), allocator),
				from_name   = strings.clone(jstr(aobj, "from_name", jstr(aobj, "name")), allocator),
				from_prompt = strings.clone(jstr(aobj, "from_prompt"), allocator),
				from_edge   = strings.clone(jstr(aobj, "from_edge", jstr(aobj, "edge")), allocator),
				spatial     = parse_spatial_anchor(aobj, allocator),
				to_ref      = trn,
				to_sref     = strings.clone(trs, allocator),
				to_role     = strings.clone(jstr(aobj, "to_role"), allocator),
				to_name     = strings.clone(jstr(aobj, "to_name"), allocator),
				to_prompt   = strings.clone(jstr(aobj, "to_prompt"), allocator),
				to_spatial  = parse_drag_dest_anchor(aobj, allocator),
				critic      = jbool(aobj, "critic", default_critic),
				auto_fix    = jbool(aobj, "auto_fix", default_auto_fix),
			})
		case "wait", "wait_stable":
			wt := jstr(aobj, "text")
			wnt := jstr(aobj, "not_text", jstr(aobj, "absent"))
			wp := jstr(aobj, "prompt")
			wc := jbool(aobj, "on_change", false)
			wac := jbool(aobj, "after_change", false)
			is_stable := op == "wait_stable" || jbool(aobj, "stable", false)
			def_ms := (len(wt) > 0 || len(wnt) > 0 || len(wp) > 0 || wc) ? 5000 : (is_stable ? 2000 : 80)
			wait_ms := step_wait_ms(aobj, def_ms)
			q_ms := jint(aobj, "quiet_ms", 70)
			append(&out, Act_Wait_Idle{
				timeout_ms        = u16(clamp(wait_ms, 10, 60_000)),
				text              = strings.clone(wt, allocator),
				not_text          = strings.clone(wnt, allocator),
				after_change      = wac,
				prompt            = strings.clone(wp, allocator),
				on_change         = wc,
				stable            = is_stable,
				quiet_ms          = u16(clamp(q_ms, 15, 2000)),
				wait_motion_first = jbool(aobj, "wait_motion_first", false),
			})
		case "goto", "navigate", "open":
			if app_q := strings.trim_space(jstr(aobj, "app")); len(app_q) > 0 {
				append(&out, Act_Goto{
					url           = fmt.aprintf("app:%s", app_q, allocator = allocator),
					expect_change = jbool(aobj, "expect_change", false),
				})
			} else {
				append(&out, Act_Goto{
					url           = strings.clone(jstr(aobj, "url", jstr(aobj, "text")), allocator),
					expect_change = jbool(aobj, "expect_change", false),
				})
			}
		case "back":
			append(&out, Act_Goto{
				url           = "back",
				expect_change = jbool(aobj, "expect_change", false),
			})
		case "home":
			append(&out, Act_Goto{
				url           = "home",
				expect_change = jbool(aobj, "expect_change", false),
			})
		case "upload":
			rn, rs := jref(aobj)
			paths := make([dynamic]string, 0, 4, allocator)
			if pv, has_p := aobj["paths"]; has_p {
				if parr, ok_p := pv.(json.Array); ok_p {
					for pe in parr {
						if ps, ok_s := pe.(json.String); ok_s && len(ps) > 0 {
							append(&paths, strings.clone(ps, allocator))
						}
					}
				}
			}
			if single := jstr(aobj, "path"); len(single) > 0 && len(paths) == 0 {
				append(&paths, strings.clone(single, allocator))
			}
			append(&out, Act_Upload{
				ref   = rn,
				sref  = strings.clone(rs, allocator),
				role  = strings.clone(jstr(aobj, "role"), allocator),
				name  = strings.clone(jstr(aobj, "name"), allocator),
				paths = paths[:],
			})
		case "dialog":
			append(&out, Act_Dialog{
				accept = jbool(aobj, "accept", true),
				text   = strings.clone(jstr(aobj, "text"), allocator),
			})
		case "checkpoint":
			append(&out, Act_Rewind{
				save_checkpoint = strings.clone(jstr(aobj, "name", jstr(aobj, "label", "checkpoint")), allocator),
			})
		case "rewind":
			append(&out, Act_Rewind{
				steps         = max(1, jint(aobj, "steps", 1)),
				to_checkpoint = strings.clone(jstr(aobj, "to_checkpoint"), allocator),
				verify_visual = jbool(aobj, "verify_visual", true),
			})
		case "mute":
			_, has_p := aobj["persist"]
			append(&out, Act_Mute{
				muted       = jbool(aobj, "muted", true),
				persist     = jbool(aobj, "persist", true),
				has_persist = has_p,
			})
		case "watch":
			append(&out, Act_Watch{
				action     = strings.clone(jstr(aobj, "action", "wait"), allocator),
				watch_id   = strings.clone(jstr(aobj, "watch_id"), allocator),
				surface    = strings.clone(jstr(aobj, "surface"), allocator),
				label      = strings.clone(jstr(aobj, "label"), allocator),
				selector   = strings.clone(jstr(aobj, "selector"), allocator),
				preset     = strings.clone(jstr(aobj, "preset"), allocator),
				trigger    = strings.clone(jstr(aobj, "trigger", "new_message"), allocator),
				match_text = strings.clone(jstr(aobj, "match_text"), allocator),
				settle_ms  = jint(aobj, "settle_ms", WATCH_DEFAULT_SETTLE),
				timeout_ms = step_wait_ms(aobj, 30_000),
			})
		case "stream":
			append(&out, Act_Stream{
				action       = strings.clone(jstr(aobj, "action", "start"), allocator),
				stream_id    = strings.clone(jstr(aobj, "stream_id"), allocator),
				surface      = strings.clone(jstr(aobj, "surface"), allocator),
				bind         = strings.clone(jstr(aobj, "bind", "local"), allocator),
				max_fps      = jint(aobj, "max_fps", STREAM_DEFAULT_FPS),
				max_width    = jint(aobj, "max_width", STREAM_DEFAULT_WIDTH),
				bitrate_kbps = jint(aobj, "bitrate_kbps", STREAM_DEFAULT_BITRATE),
				port         = max(0, jint(aobj, "port", 0)),
				interactive  = jbool(aobj, "interactive", true),
			})
		}
		if len(out) > prev_len {
			v := parse_action_verify(aobj, allocator)
			if len(v.verify_state) > 0 || v.auto_rewind || len(v.state_name) > 0 {
				action_set_verify_opts(&out[len(out) - 1], v)
			}
		}
	}
	return out
}

// A browser tab's picture for `cua_act screenshot:true`: the header line, or why there is none.
@(private = "file")
mcp_tab_screenshot :: proc(surface: string, annotate: bool, out_image: ^string) -> string {
	text, img, err := "", "", ""
	if ext_is_surface(surface) {
		text, img, err = ext_observe(surface, "screenshot", "", 0, context.temp_allocator, annotate)
	} else {
		text, img, err = ab_observe(surface, "screenshot", "", 0, context.temp_allocator, annotate)
	}
	if len(err) > 0 do return fmt.tprintf("no screenshot: %s", err)
	out_image^ = img
	return text
}

@(private = "file")
mcp_with_tab_screenshot :: proc(args: json.Object, surface, text: string, out_image: ^string, allocator := context.allocator) -> string {
	if out_image == nil || !jbool(args, "screenshot", false) do return text
	line := mcp_tab_screenshot(surface, jbool(args, "annotate", false), out_image)
	return strings.concatenate({strings.trim_right(text, "\n"), "\n", line, "\n"}, allocator)
}

mcp_dispatch_tool :: proc(
	ctx: ^Mcp_Context,
	tool_name: string,
	args: json.Object,
	allocator := context.allocator,
	out_image: ^string = nil,
) -> (payload: string, is_error: bool) {
	if out_image != nil do out_image^ = ""

	// `--text-only` mode: never capture screenshots (locally or on remote hosts).
	if ctx.text_only && tool_name == "cua_observe" {
		ref_q := strings.trim_space(jstr(args, "ref"))
		mode_q := strings.to_lower(strings.trim_space(jstr(args, "mode")), context.temp_allocator)
		if len(ref_q) == 0 && mode_q == "screenshot" {
			surface := mcp_resolve_surface_arg(ctx, args)
			if len(surface) > 0 {
				return fmt.aprintf("[%s] screenshots disabled (--text-only mode); use mode:\"snapshot\" or mode:\"tree\"", surface, allocator = allocator), false
			}
			return strings.clone("screenshots disabled (--text-only mode); use mode:\"snapshot\" or mode:\"tree\"", allocator), false
		}
	}

	// Per-call motor profile ("max" | "biometric"). Every tool that touches input can set it;
	// the process default comes from DIRI_CUA_MOTOR. Restore it when this call returns.
	prev_motor := cua_hal_get_motor()
	defer cua_hal_set_motor(prev_motor)
	if motor_arg := strings.trim_space(jstr(args, "motor")); len(motor_arg) > 0 {
		cua_hal_set_motor(i32(parse_motor_mode(motor_arg)))
	}

	// Seamless Mac -> Remote SSH Host proxy:
	// Routes automatically when `host` is set OR `surface` (or `ctx.last_surface`) is `r:<host>:<inner>`.
	// `cua_record` stays local so AVFoundation encodes chaptered H.264 MP4s on Mac from remote frames.
	if tool_name != "cua_record" {
		remote_host := strings.trim_space(jstr(args, "host"))
		if remote_host == "local" || remote_host == "This Mac" do remote_host = ""
		remote_inner := ""
		surf_arg := strings.trim_space(jstr(args, "surface"))
		if len(remote_host) == 0 && len(surf_arg) > 0 {
			if h, inner, is_r := remote_cua_parse_surface(surf_arg); is_r {
				remote_host = h
				remote_inner = inner
			}
		}
		if len(remote_host) == 0 && len(surf_arg) == 0 && len(ctx.last_surface) > 0 {
			if tool_name == "cua_observe" || tool_name == "cua_act" || tool_name == "cua_find" || tool_name == "cua_close" || tool_name == "cua_skills" {
				if h, inner, is_r := remote_cua_parse_surface(ctx.last_surface); is_r {
					remote_host = h
					remote_inner = inner
				}
			}
		}
		if len(remote_host) > 0 {
			fwd_args := args
			if len(surf_arg) == 0 && len(remote_inner) > 0 && tool_name != "cua_skills" {
				copied := make(json.Object, len(args) + 1, context.temp_allocator)
				for k, v in args do copied[k] = v
				copied["surface"] = remote_inner
				fwd_args = copied
			}
			first_sid := ""
			res_txt, res_err := remote_cua_call(remote_host, tool_name, fwd_args, allocator, out_image, &first_sid)
			defer delete(first_sid, allocator)
			if !res_err {
				if tool_name == "cua_open" && len(first_sid) > 0 {
					mcp_set_last_surface(ctx, first_sid)
				} else if tool_name == "cua_close" && (surf_arg == ctx.last_surface || len(surf_arg) == 0) {
					delete(ctx.last_surface)
					ctx.last_surface = ""
				}
			}
			return res_txt, res_err
		}
	}

	switch tool_name {
	case "check_permissions":
		p := cua_hal_check_permissions()
		rss_mb := f64(cua_hal_process_rss_bytes()) / (1024.0 * 1024.0)
		idle_s := cua_hal_hid_typing_idle_sec()
		return fmt.aprintf(
			`{{"accessibility":%s,"screen_recording":%s,"skylight":%s,"virtual_display":%s,"rss_mb":%.2f,"hid_typing_idle_sec":%.2f,"active_sessions":%d,"llama_available":%s,"llama_loaded":%s}}`,
			p.accessibility ? "true" : "false",
			p.screen_recording ? "true" : "false",
			p.skylight ? "true" : "false",
			vdisp_is_available() ? "true" : "false",
			rss_mb,
			idle_s,
			session_active_count(ctx.sm),
			cua_llama_is_available() ? "true" : "false",
			cua_llama_is_loaded() ? "true" : "false",
			allocator = allocator,
		), false

	case "cua_context":
		trace_backend("desktop")
		hc := human_context_read(context.temp_allocator)
		return human_context_to_json(&hc, allocator), false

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
			fmt.sbprintf(&sb, `,"owned_by_agent":%s`, registry_is_owned_surface(ctx.reg, info) ? "true" : "false")
			if info.display_id > 0 do fmt.sbprintf(&sb, `,"display_id":%d`, info.display_id)
			if info.is_off_space do strings.write_string(&sb, `,"off_space":true`)
			if len(info.leased_by) > 0 {
				strings.write_string(&sb, `,"leased_by":`)
				write_json_string(&sb, info.leased_by)
			}
			strings.write_byte(&sb, '}')
		}
		n_ext := 0
		if !ctx.reg.mock_only && ext_connect() do n_ext = ext_list_surfaces_json(&sb, filter, len(list) == 0)
		fmt.sbprintf(&sb, `],"count":%d`, len(list) + n_ext)
		if jbool(args, "include_context", false) {
			hc := human_context_read(context.temp_allocator)
			strings.write_string(&sb, `,"context":`)
			human_context_write_json(&hc, &sb)
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb), false

	case "cua_skills":
		trace_backend("skills")
		return skills_dispatch(ctx, args, allocator)

	case "cua_record":
		trace_backend("recorder")
		return recorder_dispatch(ctx, args, allocator)

	case "cua_watch":
		trace_backend("watch")
		return watch_dispatch_mcp(ctx, args, allocator)

	case "cua_stream":
		trace_backend("stream")
		return stream_dispatch_mcp(ctx, args, allocator)

	case "cua_repl":
		trace_backend("repl")
		return repl_dispatch(ctx, args, allocator)

	case "cua_find":
		surface := mcp_resolve_surface_arg(ctx, args)
		find_q := jstr(args, "find", jstr(args, "name"))
		role_q := jstr(args, "role")
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		spatial := parse_spatial_anchor(args, context.temp_allocator)
		has_spatial := spatial_anchor_active(spatial)
		if ext_is_surface(surface) {
			trace_backend("extension")
			defer trace_tab_origin(surface)
			if has_spatial {
				sq := Scene_Query{role = role_q, name = find_q, spatial = spatial}
				text, err := ext_find_spatial(surface, sq, allocator)
				if len(err) > 0 do return strings.clone(err, allocator), true
				return text, false
			}
			q := len(find_q) > 0 ? find_q : role_q
			text, _, err := ext_observe(surface, "snapshot", q, 3000, allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			return text, false
		}
		if surface_id_prefix(surface) == "tab" {
			trace_backend("headless")
			defer trace_tab_origin(surface)
			if has_spatial {
				sq := Scene_Query{role = role_q, name = find_q, spatial = spatial}
				text, err := ab_find_spatial(surface, sq, allocator)
				if len(err) > 0 do return strings.clone(err, allocator), true
				return text, false
			}
			q := len(find_q) > 0 ? find_q : role_q
			text, _, err := ab_observe(surface, "snapshot", q, 3000, allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			return text, false
		}
		trace_backend("desktop")
		trace_scope(.Ax)
		if has_spatial {
			_, err := registry_observe(ctx.reg, ctx.sm, surface, agent, .Tree, max(MAX_NODES, 400), context.temp_allocator)
			if len(err) > 0 {
				return strings.clone(err, allocator), true
			}
			sess := session_find_by_surface(ctx.sm, surface)
			snap := session_curr_snapshot(sess)
			g := scene_graph_from_snapshot(snap, context.temp_allocator)
			sq := Scene_Query{role = role_q, name = find_q, spatial = spatial}
			matches := scene_graph_query_all(&g, sq, 8, context.temp_allocator)
			if len(matches) == 0 || len(spatial.icon) > 0 {
				if info, found := registry_resolve_surface(ctx.reg, ctx.sm, surface, context.temp_allocator); found {
					scene_graph_enrich_from_reflex(&g, info, sq, context.temp_allocator)
					matches = scene_graph_query_all(&g, sq, 8, context.temp_allocator)
				}
			}
			res_txt := scene_format_find_results(surface, matches, sq, allocator)
			if len(matches) == 0 && sess != nil && len(find_q) > 0 {
				if hint := scroll_atlas_summary_hint(&sess.atlas, find_q, context.temp_allocator); len(hint) > 0 {
					merged := fmt.aprintf("%sscroll_atlas_summary: %s\n", res_txt, hint, allocator = allocator)
					delete(res_txt, allocator)
					return merged, false
				}
			}
			return res_txt, false
		}
		q := len(find_q) > 0 ? find_q : role_q
		text, err := registry_observe(ctx.reg, ctx.sm, surface, agent, .Tree, max(MAX_NODES, 400), allocator, q, true, len(find_q) > 0 ? role_q : "")
		if len(err) > 0 {
			delete(text)
			return strings.clone(err, allocator), true
		}
		if len(find_q) > 0 && strings.contains(text, "(no nodes match ") {
			if sess := session_find_by_surface(ctx.sm, surface); sess != nil {
				if hint := scroll_atlas_summary_hint(&sess.atlas, find_q, context.temp_allocator); len(hint) > 0 {
					merged := fmt.aprintf("%sscroll_atlas_summary: %s\n", text, hint, allocator = allocator)
					delete(text, allocator)
					return merged, false
				}
			}
		}
		return text, false

	case "cua_close":
		surface := mcp_resolve_surface_arg(ctx, args)
		close_app := jbool(args, "close_app", false)
		force_user_window := jbool(args, "force_user_window", false)
		discard_changes := jbool(args, "discard_changes", false)
		if ext_is_surface(surface) {
			trace_backend("extension")
			ok, err := ext_close(surface)
			if !ok do return strings.clone(err, allocator), true
			registry_unmark_owned_tab(ctx.reg, surface)
			return fmt.aprintf(`{{"closed":true,"surface":%q}}`, surface, allocator = allocator), false
		}
		if surface_id_prefix(surface) == "tab" {
			trace_backend("headless")
			if !force_user_window {
				t := ab_tab_for_surface(surface)
				in_ledger := ctx.reg != nil && (surface in ctx.reg.agent_opened_tabs)
				if t != nil && !t.opened && !in_ledger {
					return fmt.aprintf("refused to close pre-existing browser tab %s (not opened by this agent; pass force_user_window:true to override)", surface, allocator = allocator), true
				}
			}
			ok, err := ab_close(surface)
			registry_unmark_owned_tab(ctx.reg, surface)
			_ = session_release(ctx.sm, surface)
			if !ok do return strings.clone(err, allocator), true
			return fmt.aprintf(`{{"closed":true,"surface":%q}}`, surface, allocator = allocator), false
		}
		trace_backend("desktop")
		info, found := registry_resolve_surface(ctx.reg, ctx.sm, surface, context.temp_allocator)
		if !found do return fmt.aprintf("surface not found: %s", surface, allocator = allocator), true
		trace_app(info.app_or_url)
		res := cua_close_desktop_window(ctx.reg, info, close_app, force_user_window, discard_changes, allocator)
		if len(res.error_msg) > 0 {
			return res.error_msg, true
		}
		if !res.closed {
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			fmt.sbprintf(&sb, `{{"closed":false,"save_sheet":%s,"surface":`, res.save_sheet ? "true" : "false")
			write_json_string(&sb, surface)
			strings.write_string(&sb, `,"app":`)
			write_json_string(&sb, info.app_or_url)
			if res.save_sheet {
				strings.write_string(&sb, `,"hint":"window prompted a Save sheet and was kept open to avoid discarding unsaved changes; pass discard_changes:true to discard"`)
			}
			strings.write_byte(&sb, '}')
			return strings.to_string(sb), false
		}
		delete_key(&ctx.reg.agent_opened_windows, info.window_id)
		_ = session_release(ctx.sm, surface)
		if res.discarded {
			return fmt.aprintf(`{{"closed":true,"discarded":true,"surface":%q,"app":%q}}`, surface, info.app_or_url, allocator = allocator), false
		}
		return fmt.aprintf(`{{"closed":true,"surface":%q,"app":%q}}`, surface, info.app_or_url, allocator = allocator), false

	case "cua_observe":
		surface := mcp_resolve_surface_arg(ctx, args)
		ref_q := strings.trim_space(jstr(args, "ref"))
		annotate := jbool(args, "annotate", false)
		offset := max(0, jint(args, "offset", 0))
		if ext_is_surface(surface) {
			trace_backend("extension")
			defer trace_tab_origin(surface)
			if len(ref_q) > 0 {
				text, err := ext_observe_ref(surface, ref_q, jint(args, "max_chars", 0), allocator)
				if len(err) > 0 do return strings.clone(err, allocator), true
				return text, false
			}
			text, img, err := ext_observe(surface, strings.to_lower(jstr(args, "mode", "snapshot"), context.temp_allocator), jstr(args, "find"), jint(args, "max_chars", 0), allocator, annotate, offset)
			if len(err) > 0 do return strings.clone(err, allocator), true
			if out_image != nil do out_image^ = img
			return text, false
		}
		if surface_id_prefix(surface) == "tab" {
			trace_backend("headless")
			defer trace_tab_origin(surface)
			if len(ref_q) > 0 {
				text, err := ab_observe_ref(surface, ref_q, jint(args, "max_chars", 0), allocator)
				if len(err) > 0 do return strings.clone(err, allocator), true
				return text, false
			}
			mode_b := strings.to_lower(jstr(args, "mode", "snapshot"), context.temp_allocator)
			text, img, err := ab_observe(surface, mode_b, jstr(args, "find"), jint(args, "max_chars", 0), allocator, annotate, offset)
			if len(err) > 0 do return strings.clone(err, allocator), true
			if out_image != nil do out_image^ = img
			return text, false
		}
		trace_backend("desktop")
		trace_scope(.Ax)
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		if len(ref_q) > 0 {
			rn, _ := jref(args)
			if rn > 0 {
				if sess, lerr := session_acquire(ctx.sm, surface, agent); lerr == "" {
					snap := session_curr_snapshot(sess)
					if snap == nil {
						_, _ = registry_observe(ctx.reg, ctx.sm, surface, agent, .Tree, MAX_NODES, context.temp_allocator)
						snap = session_curr_snapshot(sess)
					}
					if snap != nil {
						if n, nok := snapshot_find_ref(snap, rn); nok {
							val_out := n.value
							max_c := jint(args, "max_chars", 0)
							if info, found := registry_resolve_surface(ctx.reg, ctx.sm, surface, context.temp_allocator); found &&
							   info.kind == .Desktop_Window && n.native_id != 0 && !(.Ocr_Derived in n.flags) {
								buf_cap := clamp(max_c > 0 ? max_c + 1 : 65536, 4096, 262144)
								live_buf := make([]u8, buf_cap, context.temp_allocator)
								got := cua_hal_ax_read_value(info.pid, n.native_id, &live_buf[0], i32(len(live_buf)))
								if got >= 0 {
									val_out = string(live_buf[:got])
								}
							}
							if max_c > 0 && len(val_out) > max_c {
								val_out = utf8_truncate_bytes(val_out, max_c)
							}
							return fmt.aprintf("[%s] @%d %s %q\n%s", surface, n.ref, node_role_short(n.role), n.label, val_out, allocator = allocator), false
						}
					}
				}
			}
			return fmt.aprintf("unknown ref %s (observe again)", ref_q, allocator = allocator), true
		}
		mode_s := strings.to_lower(jstr(args, "mode", "diff"), context.temp_allocator)
		if mode_s == "screenshot" {
			f_cnt := jint(args, "frames", 1)
			f_iv := jint(args, "interval_ms", 600)
			text, img, err := registry_capture_screenshot(ctx.reg, ctx.sm, surface, agent, annotate, 1440, allocator, f_cnt, f_iv)
			if len(err) > 0 do return strings.clone(err, allocator), true
			if out_image != nil do out_image^ = img
			return text, false
		}
		mode := Observe_Mode.Diff
		if mode_s == "tree" || mode_s == "snapshot" || offset > 0 do mode = .Tree
		if mode_s == "vision" do mode = .Vision
		max_n := jint(args, "max_nodes", 120)
		find_q := jstr(args, "find")
		inter_only := jbool(args, "interactive_only", false)

		text, err := registry_observe(ctx.reg, ctx.sm, surface, agent, mode, max_n, allocator, find_q, inter_only)
		if len(err) > 0 {
			delete(text)
			return strings.clone(err, allocator), true
		}
		if offset > 0 {
			skipped := 0
			idx := 0
			for idx < len(text) && skipped < offset {
				if text[idx] == '\n' do skipped += 1
				idx += 1
			}
			sliced := idx < len(text) ? strings.clone(text[idx:], allocator) : fmt.aprintf("(offset %d is past end)\n", offset, allocator = allocator)
			delete(text)
			return sliced, false
		}
		if offset == 0 && len(find_q) == 0 && mode == .Tree {
			if s_h := session_find_by_surface(ctx.sm, surface); s_h != nil {
				if snap_h := session_curr_snapshot(s_h); snap_h != nil {
					if s_h.seq <= 2 || snap_h.kind == .Iphone_Mirror {
						with_hint := surface_profile_append_hint(text, snap_h.kind, snap_h.url_or_app, allocator)
						delete(text, allocator)
						return with_hint, false
					}
				}
			}
		}
		return text, false

	case "cua_act":
		surface := mcp_resolve_surface_arg(ctx, args)
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		stop_ch := jbool(args, "stop_on_change", false)
		wait_for := jstr(args, "wait_for")
		fast_path := mcp_parse_fast_path_arg(args)
		arr_v, has_a := args["actions"]
		if !has_a do return strings.clone("actions array is required", allocator), true
		arr, ok_a := arr_v.(json.Array)
		if !ok_a do return strings.clone("actions must be an array", allocator), true
		trace_steps(len(arr))

		if mcp_actions_need_script(arr, surface) {
			txt, serr := mcp_run_script(ctx, args, arr, surface, agent, allocator)
			if !serr && jbool(args, "screenshot", false) && out_image != nil {
				ann := jbool(args, "annotate", false)
				f_cnt := jint(args, "frames", 1)
				f_iv := jint(args, "interval_ms", 600)
				eff_s := len(ctx.last_surface) > 0 && len(surface) == 0 ? ctx.last_surface : surface
				if surface_id_prefix(eff_s) == "tab" {
					shot := mcp_tab_screenshot(eff_s, ann, out_image)
					// The script's result is one JSON object; the line goes inside it.
					sb: strings.Builder
					strings.builder_init(&sb, allocator)
					strings.write_string(&sb, strings.trim_suffix(txt, "}"))
					strings.write_string(&sb, `,"screenshot":`)
					write_json_string(&sb, shot)
					strings.write_byte(&sb, '}')
					return strings.to_string(sb), serr
				}
				_, img, img_err := registry_capture_screenshot(ctx.reg, ctx.sm, eff_s, agent, ann, 1280, allocator, f_cnt, f_iv)
				if len(img_err) == 0 && len(img) > 0 do out_image^ = img
			}
			return txt, serr
		}

		shot_err: string
		arr, shot_err = shot_steps_to_page(surface, arr)
		if len(shot_err) > 0 do return strings.clone(shot_err, allocator), true

		if ext_is_surface(surface) {
			trace_backend("extension")
			trace_delivery("ext_script")
			defer trace_tab_origin(surface)
			ext_arr := arr
			if len(wait_for) > 0 {
				warr := make([dynamic]json.Value, 0, len(arr) + 1, context.temp_allocator)
				for item in arr do append(&warr, item)
				wobj := make(json.Object, 4, context.temp_allocator)
				wobj["op"] = json.String("wait")
				wobj["text"] = json.String(wait_for)
				wobj["duration_ms"] = json.Integer(5000)
				append(&warr, wobj)
				ext_arr = json.Array(warr)
			}
			raw, merr := json.marshal(ext_arr, allocator = context.temp_allocator)
			if merr != nil do return strings.clone("could not read the actions", allocator), true
			text, err := ext_act(surface, string(raw), jstr(args, "find"), jint(args, "max_chars", 0), allocator, false, fast_path)
			if len(err) > 0 do return strings.clone(err, allocator), true
			return mcp_with_tab_screenshot(args, surface, text, out_image, allocator), false
		}
		batch_critic := jbool(args, "critic", false)
		batch_auto_fix := jbool(args, "auto_fix", false)
		batch_locked_input := jbool(args, "locked_input", false)
		acts := mcp_parse_actions_array(arr, context.temp_allocator, batch_critic, batch_auto_fix, batch_locked_input)
		if len(wait_for) > 0 {
			append(&acts, Act_Wait_Idle{timeout_ms = 5000, text = wait_for})
		}
		if surface_id_prefix(surface) == "tab" {
			trace_backend("headless")
			trace_delivery("cdp")
			defer trace_tab_origin(surface)
			sess, lerr := session_acquire(ctx.sm, surface, agent)
			if lerr != "" do return strings.clone(lerr, allocator), true
			text, err := ab_act(surface, acts[:], jstr(args, "find"), jint(args, "max_chars", 0), allocator, ctx.sm, sess, false, fast_path)
			if len(err) > 0 do return strings.clone(err, allocator), true
			return mcp_with_tab_screenshot(args, surface, text, out_image, allocator), false
		}
		trace_backend("desktop")
		trace_scope(.Ax)
		exp_rev_i := jint(args, "expected_revision", jint(args, "ui_tree_revision", 0))
		if exp_rev_i > 0 {
			sess_rev, lerr := session_acquire(ctx.sm, surface, agent)
			if lerr != "" do return strings.clone(lerr, allocator), true
			if rok, rerr := session_check_revision(sess_rev, u64(exp_rev_i)); !rok {
				return strings.clone(rerr, allocator), true
			}
		}
		rep := session_act_batch(ctx.reg, ctx.sm, surface, agent, acts[:], stop_ch, context.temp_allocator, false, batch_locked_input, fast_path)
		if len(rep.error_msg) > 0 && rep.executed == 0 && !rep.ood_detected && !rep.guard.target_changed {
			return strings.clone(rep.error_msg, allocator), true
		}
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		fmt.sbprintf(&sb, `{{"executed":%d,"stopped_early":%s,"elapsed_ms":%.2f`,
			rep.executed, rep.stopped_early ? "true" : "false", rep.elapsed_ms)
		if !rep.mute_result.has_result || len(rep.diff_text) > 0 {
			strings.write_string(&sb, `,"diff":`)
			write_json_string(&sb, rep.diff_text)
		}
		if rep.mute_result.has_result {
			fmt.sbprintf(&sb, `,"muted":%s,"persisted":%s,"pid":%d`,
				rep.mute_result.muted ? "true" : "false",
				rep.mute_result.persisted ? "true" : "false",
				rep.mute_result.pid,
			)
			if len(rep.mute_result.surface) > 0 {
				strings.write_string(&sb, `,"surface":`)
				write_json_string(&sb, rep.mute_result.surface)
			}
		}
		if rep.state_verified do strings.write_string(&sb, `,"state_verified":true`)
		if len(rep.observed_state) > 0 {
			strings.write_string(&sb, `,"observed_state":`)
			write_json_string(&sb, rep.observed_state)
			fmt.sbprintf(&sb, `,"state_sim":%.3f`, rep.state_sim)
		}
		if rep.retried_stuck > 0 do fmt.sbprintf(&sb, `,"retried_stuck":%d`, rep.retried_stuck)
		if rep.ood_detected do strings.write_string(&sb, `,"ood_detected":true`)
		if rep.rewound do strings.write_string(&sb, `,"rewound":true`)
		critic_write_json_fields(&sb, rep.critic)
		target_guard_write_json_fields(&sb, rep.guard)
		if len(rep.error_msg) > 0 {
			strings.write_string(&sb, `,"error":`)
			write_json_string(&sb, rep.error_msg)
		}
		if len(rep.foreground) > 0 {
			strings.write_string(&sb, `,"foreground":`)
			write_json_string(&sb, rep.foreground)
		}
		if len(rep.harvested) > 0 {
			strings.write_string(&sb, `,"harvested":[`)
			for row, ri in rep.harvested {
				if ri > 0 do strings.write_byte(&sb, ',')
				write_json_string(&sb, row)
			}
			strings.write_byte(&sb, ']')
		}
		if len(rep.pipe_summary) > 0 {
			strings.write_string(&sb, `,"pipe":`)
			strings.write_string(&sb, rep.pipe_summary)
		}
		if jbool(args, "screenshot", false) && out_image != nil {
			ann := jbool(args, "annotate", false)
			f_cnt := jint(args, "frames", 1)
			f_iv := jint(args, "interval_ms", 600)
			when ODIN_OS == .Linux {
				if rep.executed > 0 && !ctx.reg.mock_only && surface_id_prefix(surface) == "win" {
					if info, found := registry_resolve_surface(ctx.reg, ctx.sm, surface, context.temp_allocator); found do cua_linux_settle(info.window_id, 250)
				}
			}
			_, img, serr := registry_capture_screenshot(ctx.reg, ctx.sm, surface, agent, ann, 1280, allocator, f_cnt, f_iv)
			if len(serr) == 0 && len(img) > 0 {
				out_image^ = img
				strings.write_string(&sb, `,"screenshot":true`)
			}
		}
		strings.write_byte(&sb, '}')
		return strings.to_string(sb), false

	case "cua_open":
		url := jstr(args, "url", jstr(args, "path", jstr(args, "target")))
		app := jstr(args, "app")
		profile := jstr(args, "profile")
		fg := jbool(args, "foreground", false)
		new_doc := jbool(args, "new_document", false)
		trace_set_origin_url(len(url) > 0 ? url : "")
		if len(app) == 0 && !fg && ab_is_web_target(url) && !ctx.reg.mock_only {
			is_file_web := ab_is_file_web_url(url)
			// Local `file://` HTML/SVG/PDF documents carry no browser login session and Chrome
			// extensions block `file://` scripting by default, so route them directly to an
			// isolated headless CDP `tab:` unless a specific profile was requested.
			if (!is_file_web || len(strings.trim_space(profile)) > 0) && (ext_connect() || (len(profile) == 0 && ext_offer_setup())) {
				trace_backend("extension")
				trace_delivery("ext_open")
				text, sid, err, unreachable := ext_open(url, jstr(args, "find"), jint(args, "max_chars", 0), allocator, profile)
				if !unreachable {
					if len(err) == 0 {
						registry_mark_owned_tab(ctx.reg, sid)
						mcp_set_last_surface(ctx, sid)
						with_hint := surface_profile_append_hint(text, .Browser_Tab, url, allocator)
						delete(text, allocator)
						return with_hint, false
					}
					if !is_file_web {
						return err, true
					}
					delete(err, allocator)
				}
			}
			if len(strings.trim_space(profile)) > 0 && !is_file_web {
				return fmt.aprintf("browser profile %q was requested, but no browser extension is connected (check Settings > Computer use)", profile, allocator = allocator), true
			}
			trace_backend("headless")
			trace_delivery("cdp_open")
			text, sid, err := ab_open(url, jstr(args, "find"), jint(args, "max_chars", 0), context.temp_allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			registry_mark_owned_tab(ctx.reg, sid)
			mcp_set_last_surface(ctx, sid)
			_, _ = session_acquire(ctx.sm, sid, jstr(args, "agent_id", DEFAULT_AGENT_ID))
			text_h := surface_profile_append_hint(text, .Browser_Tab, url, context.temp_allocator)
			if is_file_web do return strings.clone(text_h, allocator), false
			return strings.concatenate({EXT_LOGGED_OUT_NOTE, text_h}, allocator), false
		}
		trace_backend("desktop")
		trace_scope(.Ax)
		when ODIN_OS == .Darwin {
			if !ctx.reg.mock_only do _ = desktop_offer_perms()
		}
		rep := open_target(ctx.reg, url, app, fg, context.temp_allocator, new_doc)
		if len(rep.app) > 0 do trace_app(rep.app)
		if !rep.ok do return strings.clone(rep.error, allocator), true
		mcp_set_last_surface(ctx, rep.surface)
		if surface_id_prefix(rep.surface) == "mirror" {
			cua_sync_mirror_audio_for_surface(ctx.reg, rep.surface)
		}
		if len(rep.surface) > 0 && !ctx.reg.mock_only {
			agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
			want_vdisp := jbool(args, "virtual_display", false)
			req_did := u32(max(0, jint(args, "display_id", 0)))
			if want_vdisp || req_did > 0 {
				created_here := false
				target_did := req_did
				if target_did == 0 {
					vd, vok, verr := vdisp_create(
						ctx.sm,
						i32(jint(args, "width", 0)),
						i32(jint(args, "height", 0)),
						jstr(args, "name"),
						agent,
						rep.surface,
						context.temp_allocator,
					)
					if !vok do return strings.clone(verr, allocator), true
					target_did = vd.display_id
					created_here = true
				}
				mok, merr := vdisp_move_surface_to_display(ctx.reg, ctx.sm, rep.surface, target_did, agent, context.temp_allocator)
				if !mok {
					if created_here do _, _ = vdisp_remove(ctx.sm, target_did, agent, context.temp_allocator)
					return strings.clone(merr, allocator), true
				}
				_, _ = session_acquire(ctx.sm, rep.surface, agent)
				rep.display_id = target_did
			}
			pictured := false
			when ODIN_OS == .Linux {
				// Controls that can't be read are found on a picture, which is quicker to take than
				// to read and which the agent would ask for next.
				if out_image != nil && !ctx.text_only && len(jstr(args, "find")) == 0 && surface_id_prefix(rep.surface) == "win" && !cua_linux_elements() {
					if info, found := registry_resolve_surface(ctx.reg, ctx.sm, rep.surface, context.temp_allocator); found {
						_, _ = session_acquire(ctx.sm, rep.surface, agent)
						cua_linux_settle(info.window_id, 700)
						if _, img, serr := registry_capture_screenshot(ctx.reg, ctx.sm, rep.surface, agent, false, 1280, allocator, 1, 600); len(serr) == 0 && len(img) > 0 {
							out_image^ = img
							rep.snapshot = "This window's controls can't be read; use the attached screenshot."
							pictured = true
						}
					}
				}
			}
			if !pictured {
				if snap, serr := registry_observe(ctx.reg, ctx.sm, rep.surface, agent, .Tree, 100, context.temp_allocator, jstr(args, "find"), false); len(serr) == 0 && len(snap) > 0 {
					skind := surface_id_prefix(rep.surface) == "mirror" ? Surface_Kind.Iphone_Mirror : Surface_Kind.Desktop_Window
					sapp := len(rep.app) > 0 ? rep.app : url
					rep.snapshot = surface_profile_append_hint(snap, skind, sapp, context.temp_allocator)
				}
			}
		}
		return open_report_json(rep, allocator), false

	case "cua_run_task":
		surface := jstr(args, "surface")
		agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)
		goal := jstr(args, "goal")
		max_steps := jint(args, "max_steps", 12)

		// When called by a slow reasoning model inside Diri (and no form-fill `data` dict was
		// passed for local System-0 execution), delegate the whole UI goal to `@Fast` over
		// `DIRI_SOCKET` so clicking/browsing runs at ~15x speed instead of 10-25s/step!
		_, has_data := args["data"]
		if !ctx.reg.mock_only && !has_data {
			trace_backend("handoff")
			trace_delivery("diri_fast_agent")
			if hrep, delegated, herr := cua_fast_handoff(goal, surface, allocator); delegated {
				if len(herr) > 0 do return herr, true
				return hrep, false
			}
		}
		if len(surface) == 0 {
			return strings.clone("cua_run_task requires surface when no Diri fast-handoff daemon is attached", allocator), true
		}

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
			was_leased := session_find_by_surface(ctx.sm, surface) != nil
			s, err := session_acquire(ctx.sm, surface, agent)
			if err != "" do return strings.clone(err, allocator), true
			vdisp_id: u32 = 0
			want_vd := jbool(args, "virtual_display", false)
			req_did := u32(max(0, jint(args, "display_id", 0)))
			if want_vd || req_did > 0 {
				created_here := false
				target_did := req_did
				if target_did == 0 {
					vd, vok, verr := vdisp_create(
						ctx.sm,
						i32(jint(args, "width", 0)),
						i32(jint(args, "height", 0)),
						jstr(args, "name"),
						agent,
						s.surface_id,
						context.temp_allocator,
					)
					if !vok {
						if !was_leased do _ = session_release(ctx.sm, surface, agent)
						return strings.clone(verr, allocator), true
					}
					target_did = vd.display_id
					created_here = true
				}
				mok, merr := vdisp_move_surface_to_display(ctx.reg, ctx.sm, s.surface_id, target_did, agent, context.temp_allocator)
				if !mok {
					if created_here do _, _ = vdisp_remove(ctx.sm, target_did, agent, context.temp_allocator)
					if !was_leased do _ = session_release(ctx.sm, surface, agent)
					return strings.clone(merr, allocator), true
				}
				vdisp_id = target_did
			}
			audio_muted := false
			audio_note := ""
			_, has_ma := args["mute_audio"]
			if has_ma {
				want_m := jbool(args, "mute_audio", false)
				persist_m := jbool(args, "persist", false)
				ok_m, _, err_m := cua_audio_apply_mute(ctx.reg, surface, want_m, persist_m, context.temp_allocator)
				if !ok_m {
					audio_note = err_m
				} else {
					audio_muted = want_m
				}
			} else if surface_id_prefix(surface) == "mirror" {
				cua_sync_mirror_audio_for_surface(ctx.reg, surface)
				audio_muted = cua_mirror_audio_should_mute()
			}
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			fmt.sbprintf(&sb, `{{"ok":true,"slot":%d,"surface":`, s.slot)
			write_json_string(&sb, s.surface_id)
			strings.write_string(&sb, `,"agent":`)
			write_json_string(&sb, s.agent_id)
			fmt.sbprintf(&sb, `,"rgba":%d`, s.rgba)
			if vdisp_id > 0 {
				fmt.sbprintf(&sb, `,"display_id":%d`, vdisp_id)
			}
			if has_ma || surface_id_prefix(surface) == "mirror" {
				fmt.sbprintf(&sb, `,"audio_muted":%s`, audio_muted ? "true" : "false")
			}
			if len(audio_note) > 0 {
				strings.write_string(&sb, `,"audio_error":`)
				write_json_string(&sb, audio_note)
			}
			strings.write_byte(&sb, '}')
			return strings.to_string(sb), false
		case "create_display":
			vd, vok, verr := vdisp_create(
				ctx.sm,
				i32(jint(args, "width", 0)),
				i32(jint(args, "height", 0)),
				jstr(args, "name"),
				agent,
				"",
				context.temp_allocator,
			)
			if !vok do return strings.clone(verr, allocator), true
			if len(surface) > 0 {
				mok, merr := vdisp_move_surface_to_display(ctx.reg, ctx.sm, surface, vd.display_id, agent, context.temp_allocator)
				if !mok {
					_, _ = vdisp_remove(ctx.sm, vd.display_id, agent, context.temp_allocator)
					return strings.clone(merr, allocator), true
				}
				vd.surface_id = surface
			}
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			strings.write_string(&sb, `{"ok":true,"display":`)
			vdisp_write_info_json(&sb, vd)
			strings.write_byte(&sb, '}')
			return strings.to_string(sb), false
		case "list_displays":
			list := vdisp_list(ctx.sm, context.temp_allocator)
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			fmt.sbprintf(&sb, `{{"available":%s,"displays":[`, vdisp_is_available() ? "true" : "false")
			for d, idx in list {
				if idx > 0 do strings.write_byte(&sb, ',')
				vdisp_write_info_json(&sb, d)
			}
			fmt.sbprintf(&sb, `],"count":%d}}`, len(list))
			return strings.to_string(sb), false
		case "remove_display":
			did := u32(max(0, jint(args, "display_id", 0)))
			rok, rerr := vdisp_remove(ctx.sm, did, agent, context.temp_allocator)
			if !rok do return strings.clone(rerr, allocator), true
			return fmt.aprintf(`{{"ok":true,"display_id":%d}}`, did, allocator = allocator), false
		case "move_to_display":
			target_s := mcp_resolve_surface_arg(ctx, args)
			did := u32(max(0, jint(args, "display_id", 0)))
			mok, merr := vdisp_move_surface_to_display(ctx.reg, ctx.sm, target_s, did, agent, context.temp_allocator)
			if !mok do return strings.clone(merr, allocator), true
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			strings.write_string(&sb, `{"ok":true,"surface":`)
			write_json_string(&sb, target_s)
			fmt.sbprintf(&sb, `,"display_id":%d}}`, did)
			return strings.to_string(sb), false
		case "mute", "unmute":
			want_m := action == "mute"
			persist_m := jbool(args, "persist", true)
			target_s := len(surface) > 0 ? surface : ctx.last_surface
			ok_m, pid_m, err_m := cua_audio_apply_mute(ctx.reg, target_s, want_m, persist_m, allocator)
			if !ok_m do return err_m, true
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			fmt.sbprintf(&sb, `{{"ok":true,"muted":%s,"pid":%d,"persisted":%s`,
				want_m ? "true" : "false", pid_m, persist_m ? "true" : "false")
			if len(target_s) > 0 {
				strings.write_string(&sb, `,"surface":`)
				write_json_string(&sb, target_s)
			}
			strings.write_byte(&sb, '}')
			return strings.to_string(sb), false
		case "release":
			if ext_is_surface(surface) do ext_release(surface)
			ok := session_release(ctx.sm, surface, agent)
			return fmt.aprintf(`{{"ok":%s,"surface":"%s"}}`, ok ? "true" : "false", surface, allocator = allocator), false
		case "spawn_tab":
			u := jstr(args, "url", "about:blank")
			profile := jstr(args, "profile")
			if !ctx.reg.mock_only && ext_connect() {
				trace_backend("extension")
				text, sid, err, unreachable := ext_open(u, jstr(args, "find"), jint(args, "max_chars", 0), allocator, profile)
				if !unreachable {
					if len(err) > 0 do return err, true
					registry_mark_owned_tab(ctx.reg, sid)
					mcp_set_last_surface(ctx, sid)
					return text, false
				}
			}
			if len(strings.trim_space(profile)) > 0 {
				return fmt.aprintf("browser profile %q was requested, but no browser extension is connected", profile, allocator = allocator), true
			}
			trace_backend("headless")
			text, sid, err := ab_open(u, jstr(args, "find"), jint(args, "max_chars", 0), allocator)
			if len(err) > 0 do return strings.clone(err, allocator), true
			registry_mark_owned_tab(ctx.reg, sid)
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

mcp_apply_text_only :: proc(
	text_only: bool,
	payload: string,
	img_b64: string,
	allocator := context.temp_allocator,
) -> (out_payload: string, out_img_b64: string) {
	if !text_only || len(img_b64) == 0 {
		return payload, img_b64
	}
	if len(payload) > 0 {
		return fmt.aprintf("%s\n[image omitted: --text-only mode]", payload, allocator = allocator), ""
	}
	return strings.clone("[image omitted: --text-only mode]", allocator), ""
}

mcp_handle_line :: proc(
	ctx: ^Mcp_Context,
	line: string,
	allocator := context.allocator,
	defer_live: ^Cua_Live_Pending = nil,
	append_newline := false,
) -> (resp: string, has_resp: bool) {
	if defer_live != nil do defer_live^ = {}
	trimmed := strings.trim_space(line)
	if len(trimmed) == 0 do return "", false

	val, perr := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator)
	if perr != .None {
		msg := append_newline ? `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}` + "\n" : `{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}`
		return strings.clone(msg, allocator), true
	}
	root, is_obj := val.(json.Object)
	if !is_obj {
		msg := append_newline ? `{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}` + "\n" : `{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}`
		return strings.clone(msg, allocator), true
	}

	id_val, has_id := root["id"]
	method := jstr(root, "method")

	if !has_id || strings.has_prefix(method, "notifications/") {
		return "", false
	}

	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, 1024, allocator)
	strings.write_string(&sb, `{"jsonrpc":"2.0","id":`)
	write_id_json(&sb, id_val, has_id)

	switch method {
	case "initialize":
		fmt.sbprintf(&sb,
			`,"result":{{"protocolVersion":"%s","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"diri-cua","version":"%s"}},"instructions":`,
			MCP_PROTO_VERSION, DIRI_CUA_VERSION,
		)
		write_json_string(&sb, mcp_effective_instructions())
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
			if append_newline do strings.write_byte(&sb, '\n')
			return strings.to_string(sb), true
		}
		tname := jstr(params, "name")
		targs: json.Object
		if av, has_a := params["arguments"]; has_a {
			if ao, ok_ao := av.(json.Object); ok_ao {
				targs = ao
			}
		}
		img_b64 := ""
		trace_call_begin(len(trimmed))
		payload, is_err := mcp_dispatch_tool(ctx, tname, targs, context.temp_allocator, &img_b64)
		auto_hint := skills_observe_tool_call(ctx, tname, targs, payload, is_err)
		if len(auto_hint) > 0 && !is_err {
			payload = fmt.tprintf("%s\n%s", payload, auto_hint)
		}
		recorder_observe_tool_call(ctx, tname, targs, is_err)
		live_img_b64 := img_b64
		payload, img_b64 = mcp_apply_text_only(ctx != nil && ctx.text_only, payload, img_b64, context.temp_allocator)
		if defer_live != nil {
			defer_live^ = cua_live_prepare_pending(ctx, tname, targs, payload, live_img_b64, is_err)
		} else {
			cua_live_emit_after_tool(ctx, tname, targs, payload, live_img_b64, is_err)
		}
		tr := trace_call_end(tname, len(payload) + len(img_b64), is_err, is_err ? payload : "")
		reserve_sz := len(payload) + len(img_b64) + 512
		if cap(sb.buf) < reserve_sz {
			reserve(&sb.buf, reserve_sz)
		}
		strings.write_string(&sb, `,"result":{"isError":`)
		strings.write_string(&sb, is_err ? "true" : "false")
		strings.write_string(&sb, `,"content":[{"type":"text","text":`)
		write_json_string(&sb, payload)
		strings.write_byte(&sb, '}')
		if len(img_b64) > 0 && !(ctx != nil && ctx.text_only) {
			strings.write_string(&sb, `,{"type":"image","mimeType":"image/jpeg","data":`)
			write_json_string(&sb, img_b64)
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, `],`)
		trace_meta_json(&sb, tr)
		strings.write_string(&sb, `}}`)
	case:
		strings.write_string(&sb, `,"error":{"code":-32601,"message":"Method not found"}}`)
	}
	if append_newline do strings.write_byte(&sb, '\n')
	return strings.to_string(sb), true
}

mcp_run_stdio :: proc(ctx: ^Mcp_Context) {
	defer cua_live_shutdown()
	buf := make([dynamic]u8, 0, 16384)
	defer delete(buf)
	head := 0
	tmp: [16384]u8

	for {
		if head == len(buf) && ctx != nil && ctx.sm != nil && (session_active_count(ctx.sm) > 0 || vdisp_active_count(ctx.sm) > 0) {
			if coord_wait_stdin_ready(5000) == 0 {
				skip := (ctx.rec != nil && ctx.rec.active) ? ctx.rec.surface : ""
				_ = session_release_idle(ctx.sm, 90 * time.Second, skip)
				continue
			}
		}
		n, rerr := os.read(os.stdin, tmp[:])
		if n > 0 {
			append(&buf, ..tmp[:n])
			trace_mark_rx()
			for head < len(buf) {
				rel_nl := bytes.index_byte(buf[head:], '\n')
				if rel_nl < 0 do break
				nl := head + rel_nl
				line := string(buf[head:nl])
				head = nl + 1

				pending_live: Cua_Live_Pending
				resp, has_resp := mcp_handle_line(ctx, line, context.temp_allocator, &pending_live, true)
				if has_resp && len(resp) > 0 {
					// Flush the JSON-RPC response BEFORE live-stream capture/emit so the
					// MCP caller observes 0.0 ms live-stream latency.
					_, _ = os.write(os.stdout, transmute([]u8)resp)
				}
				if head == len(buf) {
					head = 0
					clear(&buf)
				}
				if pending_live.valid {
					cua_live_emit_pending(&pending_live, head < len(buf))
				}
				free_all(context.temp_allocator)
			}
			// Lazy compaction only when a partial line remains after consuming >= 4 KiB.
			if head > 0 && head >= 4096 && head * 2 >= len(buf) {
				rem := len(buf) - head
				copy(buf[:rem], buf[head:])
				resize(&buf, rem)
				head = 0
			}
		}
		if rerr != nil || n == 0 do break
	}
}

@(test)
test_mcp_text_only_strips_images_and_skips_screenshot :: proc(t: ^testing.T) {
	// 1. Response-boundary image stripping preserves text and notes omission.
	p1, img1 := mcp_apply_text_only(true, "[tab:1] screenshot 800x600", "/9j/4AAQSkZJRg==", context.temp_allocator)
	testing.expect_value(t, img1, "")
	testing.expect(t, strings.contains(p1, "[tab:1] screenshot 800x600"), p1)
	testing.expect(t, strings.contains(p1, "[image omitted: --text-only mode]"), p1)

	p2, img2 := mcp_apply_text_only(false, "[tab:1] screenshot 800x600", "/9j/4AAQSkZJRg==", context.temp_allocator)
	testing.expect_value(t, img2, "/9j/4AAQSkZJRg==")
	testing.expect_value(t, p2, "[tab:1] screenshot 800x600")

	// 2. End-to-end mcp_handle_line with text_only = true skips cua_observe(mode="screenshot")
	//    and never emits a {"type":"image",...} block, while preserving mode="tree".
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer {
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}
	nodes := [1]Ui_Node{
		{role = .Button, flags = {.Enabled, .Focusable}, bounds = {0.1, 0.1, 0.2, 0.08}, label = "Submit", native_id = 1},
	}
	registry_add_mock(&reg, "mock:textonly", .Mock_Surface, "Text Only Demo", "https://example.com", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm, text_only = true}
	defer delete(ctx.last_surface)

	r_shot, ok_shot := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"mock:textonly","mode":"screenshot"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok_shot)
	testing.expect(t, !strings.contains(r_shot, `"type":"image"`), r_shot)
	testing.expect(t, strings.contains(r_shot, `"isError":false`), r_shot)
	testing.expect(t, strings.contains(r_shot, `--text-only mode`), r_shot)

	r_tree, ok_tree := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"mock:textonly","mode":"tree"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok_tree)
	testing.expect(t, !strings.contains(r_tree, `"type":"image"`), r_tree)
	testing.expect(t, strings.contains(r_tree, "Submit"), r_tree)
}

@(test)
test_mcp_expected_revision_guard :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer {
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}
	nodes := [1]Ui_Node{
		{role = .Button, flags = {.Enabled, .Focusable}, bounds = {0.1, 0.1, 0.2, 0.08}, label = "Save", native_id = 1},
	}
	registry_add_mock(&reg, "mock:rev", .Mock_Surface, "Rev Test", "app", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	_, ok_obs := mcp_handle_line(
		&ctx,
		`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cua_observe","arguments":{"surface":"mock:rev","mode":"tree"}}}`,
		context.temp_allocator,
	)
	testing.expect(t, ok_obs)
	sess, _ := session_acquire(&sm, "mock:rev", DEFAULT_AGENT_ID)
	rev := sess.tree_revision
	testing.expect(t, rev > 0, "revision should be set after observe")

	stale_req := fmt.tprintf(`{{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{{"name":"cua_act","arguments":{{"surface":"mock:rev","expected_revision":%d,"actions":[{{"op":"click","ref":1}}]}}}}}}`, rev - 1)
	r_stale, ok_s := mcp_handle_line(&ctx, stale_req, context.temp_allocator)
	testing.expect(t, ok_s)
	testing.expect(t, strings.contains(r_stale, `"isError":true`), r_stale)
	testing.expect(t, strings.contains(r_stale, "stale_tree"), r_stale)

	fresh_req := fmt.tprintf(`{{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{{"name":"cua_act","arguments":{{"surface":"mock:rev","expected_revision":%d,"actions":[{{"op":"click","ref":1}}]}}}}}}`, rev)
	r_fresh, ok_f := mcp_handle_line(&ctx, fresh_req, context.temp_allocator)
	testing.expect(t, ok_f)
	testing.expect(t, strings.contains(r_fresh, `"isError":false`), r_fresh)
}
