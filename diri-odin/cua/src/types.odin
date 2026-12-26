package cua

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI CUA — UNIFIED CORE TYPES
//
// One unified representation across Browser tabs (Extension + Headless CDP),
// macOS apps (Batched AX + SkyLight + ScreenCaptureKit + Vision ANE OCR),
// iOS Simulators, iPhone Mirroring, and remote surfaces.
// ═════════════════════════════════════════════════════════════════════════════

DIRI_CUA_VERSION :: "0.2.0"
MAX_SESSIONS     :: 16
DEFAULT_AGENT_ID :: "agent-0"
MAX_NODES        :: 256
SESSION_ARENA_KB :: 2048 // 2 MiB per ping-pong half => 4 MiB hard cap per agent

Surface_Kind :: enum u8 {
	Browser_Tab,
	Desktop_Window,
	Ios_Simulator,
	Iphone_Mirror,
	Remote_Proxy,
	Mock_Surface,
}

surface_kind_str :: proc(k: Surface_Kind) -> string {
	switch k {
	case .Browser_Tab:    return "browser_tab"
	case .Desktop_Window: return "desktop_window"
	case .Ios_Simulator:  return "ios_simulator"
	case .Iphone_Mirror:  return "iphone_mirror"
	case .Remote_Proxy:   return "remote_proxy"
	case .Mock_Surface:   return "mock"
	}
	return "unknown"
}

Node_Role :: enum u8 {
	Generic     = 0,
	Button      = 1,
	Link        = 2,
	Text_Field  = 3,
	Checkbox    = 4,
	Select      = 5,
	Tab         = 6,
	Menu_Item   = 7,
	Image       = 8,
	Static_Text = 9,
	Scroll_Area = 10,
	Slider      = 11,
	Switch      = 12,
	Table       = 13,
	Row         = 14,
	Cell        = 15,
	Menu        = 16,
	Disclosure  = 17,
	Dialog      = 18,
}

node_role_short :: proc(r: Node_Role) -> string {
	switch r {
	case .Generic:     return "el"
	case .Button:      return "btn"
	case .Link:        return "link"
	case .Text_Field:  return "input"
	case .Checkbox:    return "check"
	case .Select:      return "select"
	case .Tab:         return "tab"
	case .Menu_Item:   return "menu"
	case .Image:       return "img"
	case .Static_Text: return "text"
	case .Scroll_Area: return "scroll"
	case .Slider:      return "slider"
	case .Switch:      return "switch"
	case .Table:       return "table"
	case .Row:         return "row"
	case .Cell:        return "cell"
	case .Menu:        return "menugrp"
	case .Disclosure:  return "toggle"
	case .Dialog:      return "dialog"
	}
	return "el"
}

parse_role_filter :: proc(s: string) -> (Node_Role, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "btn", "button":                               return .Button, true
	case "link", "a":                                   return .Link, true
	case "input", "textfield", "textbox", "searchbox", "textarea": return .Text_Field, true
	case "check", "checkbox", "radio", "radiobutton":   return .Checkbox, true
	case "select", "combobox", "dropdown":              return .Select, true
	case "tab":                                         return .Tab, true
	case "menu", "menuitem":                            return .Menu_Item, true
	case "img", "image":                                return .Image, true
	case "text", "statictext":                          return .Static_Text, true
	case "scroll", "scrollarea":                        return .Scroll_Area, true
	case "slider", "spinbutton":                        return .Slider, true
	case "switch":                                      return .Switch, true
	case "table", "outline", "list":                    return .Table, true
	case "row":                                         return .Row, true
	case "cell", "gridcell":                            return .Cell, true
	case "toggle", "disclosure":                        return .Disclosure, true
	case "dialog", "sheet", "popover":                  return .Dialog, true
	}
	return .Generic, false
}

Node_Flag :: enum u16 {
	Focusable     = 0,
	Focused       = 1,
	Enabled       = 2,
	Checked       = 3,
	Editable      = 4,
	Scrollable    = 5,
	Ocr_Derived   = 6,
	Expanded      = 7,
	Selected      = 8,
	Secure         = 9,
	Window_Chrome  = 10,
	Menu_Collapsed = 11,
}

Node_Flags :: bit_set[Node_Flag; u16]

Rect :: struct {
	x, y, w, h: f32, // Normalized 0..1 relative to surface viewport
}

rect_center :: proc(r: Rect) -> (f32, f32) {
	return r.x + r.w * 0.5, r.y + r.h * 0.5
}

Ui_Node :: struct {
	ref:           u16, // Ephemeral @1..@N assigned after compaction
	parent:        u16,
	role:          Node_Role,
	flags:         Node_Flags,
	bounds:        Rect,
	label:         string,
	value:         string,
	automation_id: string, // macOS AXIdentifier / UIA AutomationId / AT-SPI accessible_id when present
	url:           string, // AXURL on Link nodes when present
	native_id:     u64,    // CDP backendNodeId, AX element token, or synthetic hash
}

Fast_Path_Mode :: enum u8 {
	Off    = 0, // Default: standard observe/act flow, zero pre-action guard overhead
	Shadow = 1, // Log-only: run O(1) guard & report drift telemetry without blocking dispatch
	Guard  = 2, // Strict: refuse cleanly BEFORE input injection if target drifted
}

fast_path_mode_str :: proc(m: Fast_Path_Mode) -> string {
	switch m {
	case .Off:    return "off"
	case .Shadow: return "shadow"
	case .Guard:  return "guard"
	}
	return "off"
}

parse_fast_path_mode :: proc(s: string) -> Fast_Path_Mode {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "guard", "strict", "on", "true", "1": return .Guard
	case "shadow", "log", "warn":              return .Shadow
	}
	return .Off
}

Target_Guard_Reason :: enum u8 {
	None              = 0,
	Gone              = 1,
	Role_Changed      = 2,
	Relabelled        = 3,
	Moved             = 4,
	Resized           = 5,
	Hit_Test_Mismatch = 6,
	Window_Mismatch   = 7,
	Pixel_Changed     = 8,
}

target_guard_reason_str :: proc(r: Target_Guard_Reason) -> string {
	switch r {
	case .None:              return "none"
	case .Gone:              return "gone"
	case .Role_Changed:      return "role_changed"
	case .Relabelled:        return "relabelled"
	case .Moved:             return "moved"
	case .Resized:           return "resized"
	case .Hit_Test_Mismatch: return "hit_test_mismatch"
	case .Window_Mismatch:   return "window_mismatch"
	case .Pixel_Changed:     return "pixel_changed"
	}
	return "none"
}

// Lightweight read-time target fingerprint stored per @ref inside the snapshot arena.
Target_Fingerprint :: struct {
	ref:         u16,
	native_id:   u64,
	role:        Node_Role,
	label:       string, // Slices snapshot node label in arena
	bounds:      Rect,   // Normalized 0..1 relative to surface viewport
	window_id:   u32,
	ocr_derived: bool,
	has_crop:    bool,
	crop_dhash:  u64,
	crop_luma:   []u8,   // 256-byte 16x16 luma slice in snapshot arena when has_crop is true
	crop_w_norm: f32,
	crop_h_norm: f32,
}

Ui_Snapshot :: struct {
	seq:          u64,
	revision:     u64, // Monotonic ui_tree_revision; unchanged when snapshot content hash is unchanged
	surface_id:   string,
	kind:         Surface_Kind,
	title:        string,
	url_or_app:   string,
	window_id:    u32,
	nodes:        []Ui_Node,
	fingerprints: []Target_Fingerprint,
	hash:         u64,
}

Surface_Info :: struct {
	id:           string, // e.g. "tab:A1B2", "win:4201", "sim:UDID", "mirror:982"
	kind:         Surface_Kind,
	title:        string,
	app_or_url:   string,
	bundle_id:    string,
	pid:          i32,
	window_id:    u32,
	display_id:   u32, // Non-zero when hosted on an agent-owned virtual display
	layer:        i32,
	viewport_w:   f32,
	viewport_h:   f32,
	is_off_space: bool,
	is_chromium:  bool,
	leased_by:    string, // Empty when free
	ws_url:       string, // CDP websocket URL for browser tabs
	udid:         string, // Simulator UDID for iOS Simulators
}

Observe_Mode :: enum u8 {
	Tree,       // Full compact @ref snapshot
	Diff,       // Only +added / -removed / ~changed since previous observe
	Vision,     // Force ScreenCaptureKit + Neural Engine OCR / visual capture
	Screenshot, // JPEG image capture (with optional Set-of-Marks boxes)
}

// ── Atomic Action Batch Types ────────────────────────────────────────────────

Action_Verify :: struct {
	verify_state: string, // optional expected visual state name checked after the step
	auto_rewind:  bool,   // if OOD detected, automatically rewind to pre-step checkpoint
	state_name:   string, // optional state label to auto-learn on verified runs
}

// ── Unified Spatial Relational Anchor Types ─────────────────────────────────

Spatial_Anchor :: struct {
	same_row_as: string, // anchor label/text (supports | alternatives)
	right_of:    string,
	left_of:     string,
	below:       string,
	above:       string,
	inside:      string,
	near:        string,
	near_radius: f32,    // optional max Euclidean radius for `near` (0 = unbounded)
	icon:        string, // semantic/visual icon label (e.g. "trash", "Send", "top-right icon", "gear")
}

Drag_Destination_Anchor :: struct {
	to_right_of: string,
	to_left_of:  string,
	to_below:    string,
	to_above:    string,
	to_inside:   string,
	to_near:     string,
}

// ── Cross-Device Continuity Types ───────────────────────────────────────────

Continuity_Extract_Kind :: enum u8 {
	Auto         = 0,
	Text         = 1,
	Otp          = 2,
	Url          = 3,
	Email        = 4,
	Phone_Number = 5,
	Invoice      = 6,
	Rows         = 7,
}

Continuity_Format :: enum u8 {
	Auto     = 0,
	Raw      = 1,
	Tsv      = 2,
	Csv      = 3,
	Markdown = 4,
	Json     = 5,
	Lines    = 6,
}

Act_Click :: struct {
	ref:           u16, // >0 resolves via snapshot node; 0 uses semantic or raw (x, y)
	x, y:          f32,
	phone_coords:  bool, // true when (x, y) are 0..1 inside the mirrored phone bezel (px/py)
	double:        bool,
	right:         bool,
	confirm:       bool, // true => show restrained inline confirmation pill anchored beside the target before clicking
	sref:          string, // browser ref ("e12")
	role:          string, // optional semantic fallback: role ("button", "link", ...)
	name:          string, // optional semantic fallback: label substring ("Save")
	prompt:        string, // optional visual target prompt for Apple Silicon Reflex sidecar
	callout:       string, // optional brief action callout shown beside the target highlight
	anchor:        string, // legacy spatial graph anchor label (e.g. "Invoice #402")
	relation:      string, // legacy spatial relation (right_of, left_of, below, above, inside, same_row, nearest_to)
	target_kind:   string, // legacy spatial target kind (any, text, control, icon, input, button, row)
	spatial:       Spatial_Anchor,
	nth:           int,    // 0-based match index for semantic fallback
	expect_change: bool,   // on mirror: if frame_hash doesn't change within 180ms, retry tap once automatically
	verify_state:  string,
	auto_rewind:   bool,
	state_name:    string,
}

Fill_Mode :: enum u8 {
	Replace = 0, // clear / select-all then insert (default for "fill")
	Insert  = 1, // insert at current caret without replacing existing content (default for "type")
	Start   = 2, // move caret to start of field, then insert
	End     = 3, // move caret to end of field, then insert
}

parse_fill_mode :: proc(s: string, default_insert := false) -> Fill_Mode {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "replace", "overwrite":          return .Replace
	case "insert", "caret", "cursor":     return .Insert
	case "start", "prepend", "beginning": return .Start
	case "end", "append":                 return .End
	}
	return default_insert ? .Insert : .Replace
}

Act_Fill :: struct {
	ref:          u16,
	text:         string,
	submit:       bool,
	paste:            bool, // opt-in clipboard paste fast-path (~20ms) with clipboard restore & HID fallback
	locked_input:     bool, // opt-in keys-only typing when macOS is screen-locked
	has_locked_input: bool, // true when per-action locked_input was explicitly set
	mode:         Fill_Mode,
	sref:         string,
	role:         string,
	name:         string,
	spatial:      Spatial_Anchor,
	nth:          int,
	select_text:  string, // optional exact substring inside field/editor to select (and replace if text != "")
	critic:       bool,   // optional post-action text-landing micro-critic (ocr_delta / AXValue)
	auto_fix:     bool,   // if critic detects stray prefix / Unicode drop, retry cleanly once
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Key :: struct {
	key:               string, // "Enter", "Escape", "Tab", "Backspace", "a", "f5", etc.
	mods:              u8,     // 1=shift, 2=ctrl, 4=alt, 8=cmd
	force_user_window: bool,   // explicitly allow destructive Cmd+W / Cmd+Q on a human-owned window
	locked_input:      bool,   // opt-in keys-only key press when macOS is screen-locked
	has_locked_input:  bool,   // true when per-action locked_input was explicitly set
	verify_state:      string,
	auto_rewind:       bool,
	state_name:        string,
}

Act_Scroll :: struct {
	ref:          u16,
	dx, dy:       f32,
	sref:         string,
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Swipe :: struct {
	x0, y0:       f32,
	x1, y1:       f32,
	phone_coords: bool,
	no_inertia:   bool, // true => ease-out + pre-up dwell so scrollable lists stop dead still
	duration_ms:  u16,
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Drag :: struct {
	x0, y0:       f32,
	x1, y1:       f32,
	from_x:       f32,
	from_y:       f32,
	has_from_xy:  bool,
	to_x:         f32,
	to_y:         f32,
	has_to_xy:    bool,
	dx, dy:       f32,
	has_delta:    bool,
	duration_ms:  u16,
	mods:         u8,
	from_ref:     u16,
	from_sref:    string,
	from_role:    string,
	from_name:    string,
	from_prompt:  string, // optional visual source prompt for Apple Silicon Reflex sidecar
	from_edge:    string,
	spatial:      Spatial_Anchor,
	to_ref:       u16,
	to_sref:      string,
	to_role:      string,
	to_name:      string,
	to_prompt:    string, // optional visual destination prompt for Apple Silicon Reflex sidecar
	to_spatial:   Drag_Destination_Anchor,
	critic:       bool,   // optional post-action 0.36ms Metal canvas_inspect critic
	auto_fix:     bool,   // if critic detects <50% zoom, auto-frame (Shift+1 / Cmd+0)
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Hover :: struct {
	ref:          u16,
	x, y:         f32,
	sref:         string,
	role:         string,
	name:         string,
	spatial:      Spatial_Anchor,
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Clear :: struct {
	ref:          u16,
	sref:         string,
	role:         string,
	name:         string,
	spatial:      Spatial_Anchor,
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Select :: struct {
	ref:          u16,
	text:         string,
	sref:         string,
	role:         string,
	name:         string,
	spatial:      Spatial_Anchor,
	nth:          int,
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Scroll_To :: struct {
	ref:          u16,
	sref:         string,
	name:         string, // on mirror/desktop: auto-scroll list until this label (or | alternatives) appears
	direction:    string, // "down" (default) or "up"
	max_scrolls:  int,
	use_atlas:    bool,   // consult live Scroll_Atlas for exact bidirectional delta jump (default true)
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Scroll_To_Top :: struct {
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Harvest_List :: struct {
	max_pages:    int,    // default 5, clamped 1..15
	direction:    string, // "down" (default) or "up"
	stop_text:    string, // optional | OR-separated stop condition
	into:         string, // optional "@pipe:<name>" destination for zero-token ingestion
	dedupe_by:    string, // optional dedupe key column when writing to `into`
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Menu :: struct {
	path:              string, // "File > Export > PDF..."
	force_user_window: bool,   // explicitly allow Quit / Close on a human-owned window
	verify_state:      string,
	auto_rewind:       bool,
	state_name:        string,
}

Act_Wait_Idle :: struct {
	timeout_ms:        u16,
	text:              string, // wait until this text appears on the surface
	not_text:          string, // | OR-separated: wait until NONE of these tokens remain visible
	after_change:      bool,   // record pre-wait frame_hash and wait for change before testing text/not_text
	prompt:            string, // optional visual prompt for zero-token Reflex visual watch
	on_change:         bool,   // wait for any real pixel change via Metal tile-diff
	stable:            bool,   // wait for exact visual settle via Metal tile-diff when Reflex is installed
	quiet_ms:          u16,    // quiet duration in ms for stable detection (default 70)
	wait_motion_first: bool,   // wait for animation to start before settling
	verify_state:      string,
	auto_rewind:       bool,
	state_name:        string,
}

Act_Goto :: struct {
	url:           string,
	expect_change: bool, // on mirror: if frame_hash remains unchanged after `back`, wait ~120ms and retry once
	verify_state:  string,
	auto_rewind:   bool,
	state_name:    string,
}

Act_Upload :: struct {
	ref:          u16,
	sref:         string,
	role:         string,
	name:         string,
	paths:        []string,
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Dialog :: struct {
	accept:       bool,
	text:         string, // optional prompt text
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Patch_Text :: struct {
	ref:          u16,
	sref:         string,
	role:         string,
	name:         string,
	find_text:    string,
	replace_text: string,
	occurrence:   int,    // 0-based match index
	section:      string, // optional heading/section to jump to via background Find first
	verify_ocr:   bool,   // verify landing via 5ms Reflex ocr_delta
	critic:       bool,   // post-action text-landing micro-critic
	auto_fix:     bool,   // retry once cleanly if critic detects mismatch
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Act_Rewind :: struct {
	steps:           int,
	to_checkpoint:   string,
	save_checkpoint: string, // non-empty => save named checkpoint instead of rewinding
	verify_visual:   bool,
}

Act_Mute :: struct {
	muted:       bool,
	persist:     bool,
	has_persist: bool,
}

Act_Watch :: struct {
	action:      string,
	watch_id:    string,
	surface:     string,
	label:       string,
	selector:    string,
	preset:      string,
	trigger:     string,
	match_text:  string,
	settle_ms:   int,
	timeout_ms:  int,
}

Act_Stream :: struct {
	action:       string,
	stream_id:    string,
	surface:      string,
	bind:         string,
	max_fps:      int,
	max_width:    int,
	bitrate_kbps: int,
	port:         int,
	interactive:  bool,
}

Gesture_Kind :: enum u8 {
	Pinch      = 1,
	Rotate     = 2,
	Smart_Zoom = 3,
	Pan        = 4,
	Swipe      = 5,
}

gesture_kind_str :: proc(k: Gesture_Kind) -> string {
	switch k {
	case .Pinch:      return "pinch"
	case .Rotate:     return "rotate"
	case .Smart_Zoom: return "smart_zoom"
	case .Pan:        return "pan"
	case .Swipe:      return "swipe"
	}
	return "pinch"
}

parse_gesture_kind :: proc(s: string) -> (Gesture_Kind, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "pinch", "magnify", "zoom":                          return .Pinch, true
	case "rotate":                                            return .Rotate, true
	case "smart_zoom", "smartzoom", "smart_magnify", "smartmagnify": return .Smart_Zoom, true
	case "pan":                                               return .Pan, true
	case "swipe":                                             return .Swipe, true
	}
	return .Pinch, false
}

Gesture_Phase :: enum u8 {
	None      = 0,
	Began     = 1,
	Changed   = 2,
	Ended     = 4,
	Cancelled = 8,
}

Gesture_Sample :: struct {
	phase: Gesture_Phase,
	delta: f64,
	dx:    f64,
	dy:    f64,
}

// Smoothstep phase curve (`Began -> N Changed -> Ended`) whose deltas sum identically to
// `(value, dx, dy)` while ramping velocity smoothly from 0 -> peak -> 0.
gesture_build_phase_curve :: proc(
	kind: Gesture_Kind,
	value: f64,
	dx, dy: f64,
	steps: int,
	allocator := context.temp_allocator,
) -> []Gesture_Sample {
	if kind == .Smart_Zoom {
		out := make([]Gesture_Sample, 1, allocator)
		out[0] = Gesture_Sample{phase = .None}
		return out
	}
	if kind == .Swipe {
		out := make([]Gesture_Sample, 2, allocator)
		out[0] = Gesture_Sample{phase = .Began, dx = dx, dy = dy}
		out[1] = Gesture_Sample{phase = .Ended}
		return out
	}
	n := clamp(steps > 0 ? steps : 12, 1, 60)
	out := make([]Gesture_Sample, n + 2, allocator)
	out[0] = Gesture_Sample{phase = .Began}
	prev_s: f64 = 0.0
	for i in 1 ..= n {
		t := f64(i) / f64(n)
		cur_s := t * t * (3.0 - 2.0 * t)
		w := cur_s - prev_s
		prev_s = cur_s
		out[i] = Gesture_Sample{
			phase = .Changed,
			delta = value * w,
			dx    = dx * w,
			dy    = dy * w,
		}
	}
	out[n + 1] = Gesture_Sample{phase = .Ended}
	return out
}

Act_Gesture :: struct {
	gesture:      Gesture_Kind,
	ref:          u16,
	sref:         string,
	role:         string,
	name:         string,
	spatial:      Spatial_Anchor,
	x, y:         f32,
	has_xy:       bool,
	value:        f64, // pinch magnification delta (+0.5 / -0.3) or rotate degrees
	dx, dy:       f64, // pan / swipe delta
	steps:        int, // default 12
	duration_ms:  int, // default 220
	verify_state: string,
	auto_rewind:  bool,
	state_name:   string,
}

Action :: union {
	Act_Click,
	Act_Fill,
	Act_Key,
	Act_Scroll,
	Act_Swipe,
	Act_Drag,
	Act_Hover,
	Act_Clear,
	Act_Select,
	Act_Scroll_To,
	Act_Scroll_To_Top,
	Act_Harvest_List,
	Act_Patch_Text,
	Act_Menu,
	Act_Wait_Idle,
	Act_Goto,
	Act_Upload,
	Act_Dialog,
	Act_Rewind,
	Act_Mute,
	Act_Watch,
	Act_Stream,
	Act_Gesture,
}

action_verify_opts :: proc(act: Action) -> Action_Verify {
	switch a in act {
	case Act_Click:         return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Fill:          return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Key:           return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Scroll:        return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Swipe:         return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Drag:          return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Hover:         return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Clear:         return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Select:        return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Scroll_To:     return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Scroll_To_Top: return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Harvest_List:  return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Patch_Text:    return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Menu:          return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Wait_Idle:     return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Goto:          return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Upload:        return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Dialog:        return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Gesture:       return {a.verify_state, a.auto_rewind, a.state_name}
	case Act_Rewind, Act_Mute, Act_Watch, Act_Stream: return {}
	}
	return {}
}

action_set_verify_opts :: proc(act: ^Action, v: Action_Verify) {
	if act == nil do return
	switch &a in act^ {
	case Act_Click:         a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Fill:          a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Key:           a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Scroll:        a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Swipe:         a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Drag:          a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Hover:         a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Clear:         a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Select:        a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Scroll_To:     a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Scroll_To_Top: a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Harvest_List:  a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Patch_Text:    a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Menu:          a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Wait_Idle:     a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Goto:          a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Upload:        a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Dialog:        a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Gesture:       a.verify_state = v.verify_state; a.auto_rewind = v.auto_rewind; a.state_name = v.state_name
	case Act_Rewind, Act_Mute, Act_Watch, Act_Stream:
	}
}

// ── Cursor Telemetry (120Hz GPU multiplayer cursors at ~0% idle CPU) ─────────

Motion_Kind :: enum u8 {
	Move   = 0,
	Click  = 1,
	Fill   = 2,
	Scroll = 3,
	Swipe  = 4,
	Hide   = 5,
	Drag   = 6,
}

Motion_Event :: struct {
	agent_slot: u32,
	kind:       Motion_Kind,
	from_x:     f32,
	from_y:     f32,
	to_x:       f32,
	to_y:       f32,
	target:     Rect,
	rgba:       u32,
	surface_id: string,
	agent_name: string,
	label:      string,
}

// High-contrast, grounded palette for 10+ simultaneous agents (no neon purple slop).
AGENT_PALETTE :: [10]u32{
	0x2563EBFF, // Cobalt
	0x059669FF, // Emerald
	0xD97706FF, // Amber
	0xDC2626FF, // Crimson
	0x0891B2FF, // Cyan
	0x4F46E5FF, // Indigo
	0xEA580CFF, // Rust
	0x16A34AFF, // Forest
	0x0284C7FF, // Sky
	0xB45309FF, // Ochre
}

TINT_ENV :: "DIRI_CUA_TINT"
CURSOR_NEUTRAL_RGBA :: 0x059669FF

// Motor profile: how the agent's synthetic input is delivered to the OS.
//   .Max:       teleporting clicks + instant keystrokes (benchmark speed).
//   .Biometric: human minimum-jerk curved trajectories with natural overshoot,
//               log-normal digraph-aware typing cadence, and organic dwell
//               variance on taps and scrolls. Perception stays at ANE speed;
//               only the outgoing motor signal is slowed to human time.
Motor_Mode :: enum u8 {
	Max = 0,
	Biometric = 1,
}

MOTOR_ENV :: "DIRI_CUA_MOTOR"

parse_motor_mode :: proc(s: string) -> Motor_Mode {
	low := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	if low == "biometric" || low == "human" || low == "organic" do return .Biometric
	return .Max
}

parse_tint_hex :: proc(s: string) -> u32 {
	h := s
	if len(h) > 0 && h[0] == '#' do h = h[1:]
	if len(h) != 6 do return 0
	v: u32 = 0
	for c in transmute([]u8)h {
		d: u32
		switch c {
		case '0'..='9': d = u32(c - '0')
		case 'a'..='f': d = u32(c - 'a' + 10)
		case 'A'..='F': d = u32(c - 'A' + 10)
		case: return 0
		}
		v = v << 4 | d
	}
	return v << 8 | 0xFF
}

agent_color_for_slot :: proc(slot: u32) -> u32 {
	pal := AGENT_PALETTE
	return pal[slot % u32(len(pal))]
}

motion_event_to_json :: proc(ev: ^Motion_Event, sb: ^strings.Builder) {
	kind_s := "move"
	switch ev.kind {
	case .Move:   kind_s = "move"
	case .Click:  kind_s = "click"
	case .Fill:   kind_s = "fill"
	case .Scroll: kind_s = "scroll"
	case .Swipe:  kind_s = "swipe"
	case .Hide:   kind_s = "hide"
	case .Drag:   kind_s = "drag"
	}
	strings.write_string(sb, `{"ev":"cursor","slot":`)
	fmt.sbprintf(sb, `%d,"kind":"%s","rgba":%d,"from":[%.4f,%.4f],"to":[%.4f,%.4f],"rect":[%.4f,%.4f,%.4f,%.4f],"surface":`,
		ev.agent_slot, kind_s, ev.rgba,
		ev.from_x, ev.from_y, ev.to_x, ev.to_y,
		ev.target.x, ev.target.y, ev.target.w, ev.target.h,
	)
	write_json_string(sb, ev.surface_id)
	strings.write_string(sb, `,"agent":`)
	write_json_string(sb, ev.agent_name)
	if len(ev.label) > 0 {
		strings.write_string(sb, `,"label":`)
		write_json_string(sb, ev.label)
	}
	strings.write_byte(sb, '}')
}

write_json_string :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	i := 0
	for i < len(s) {
		b := s[i]
		if b < 0x80 {
			switch b {
			case '"':  strings.write_string(sb, `\"`)
			case '\\': strings.write_string(sb, `\\`)
			case '\n': strings.write_string(sb, `\n`)
			case '\r': strings.write_string(sb, `\r`)
			case '\t': strings.write_string(sb, `\t`)
			case:
				if b < 0x20 {
					fmt.sbprintf(sb, "\\u%04x", b)
				} else {
					strings.write_byte(sb, b)
				}
			}
			i += 1
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && w == 1 {
				// Replace stray invalid UTF-8 bytes (e.g. truncated OCR buffers) so JSON stdout stays strictly valid UTF-8.
				strings.write_string(sb, `\ufffd`)
				i += 1
			} else {
				strings.write_string(sb, s[i:i+w])
				i += w
			}
		}
	}
	strings.write_byte(sb, '"')
}
