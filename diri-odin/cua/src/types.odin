package cua

import "core:fmt"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI CUA — UNIFIED CORE TYPES
//
// One unified representation across Browser tabs (CDP), macOS apps (AX +
// ScreenCaptureKit + Vision OCR), iOS Simulators, iPhone Mirroring, and remote
// surfaces. Zero heap bloat: fixed-cap structs + per-session ping-pong arenas.
// ═════════════════════════════════════════════════════════════════════════════

DIRI_CUA_VERSION :: "0.1.0"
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
	Generic,
	Button,
	Link,
	Text_Field,
	Checkbox,
	Select,
	Tab,
	Menu_Item,
	Image,
	Static_Text,
	Scroll_Area,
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
	}
	return "el"
}

Node_Flag :: enum u8 {
	Focusable,
	Focused,
	Enabled,
	Checked,
	Editable,
	Scrollable,
	Ocr_Derived,
}

Node_Flags :: bit_set[Node_Flag; u8]

Rect :: struct {
	x, y, w, h: f32, // Normalized 0..1 relative to surface viewport
}

rect_center :: proc(r: Rect) -> (f32, f32) {
	return r.x + r.w * 0.5, r.y + r.h * 0.5
}

Ui_Node :: struct {
	ref:       u16, // Ephemeral @1..@N assigned after compaction
	parent:    u16,
	role:      Node_Role,
	flags:     Node_Flags,
	bounds:    Rect,
	label:     string,
	value:     string,
	native_id: u64, // CDP backendNodeId, AX element token, or synthetic hash
}

Ui_Snapshot :: struct {
	seq:        u64,
	surface_id: string,
	kind:       Surface_Kind,
	title:      string,
	url_or_app: string,
	nodes:      []Ui_Node,
	hash:       u64,
}

Surface_Info :: struct {
	id:           string, // e.g. "tab:A1B2", "win:4201", "sim:UDID", "mirror:982"
	kind:         Surface_Kind,
	title:        string,
	app_or_url:   string,
	pid:          i32,
	window_id:    u32,
	viewport_w:   f32,
	viewport_h:   f32,
	leased_by:    string, // Empty when free
	ws_url:       string, // CDP websocket URL for browser tabs
	udid:         string, // Simulator UDID for iOS Simulators
}

Observe_Mode :: enum u8 {
	Tree,   // Full compact @ref snapshot
	Diff,   // Only +added / -removed / ~changed since previous observe
	Vision, // Force ScreenCaptureKit + Neural Engine OCR / visual capture
}

// ── Atomic Action Batch Types ────────────────────────────────────────────────

Act_Click :: struct {
	ref:    u16, // >0 resolves via snapshot node; 0 uses raw (x, y)
	x, y:   f32,
	double: bool,
	right:  bool,
	sref:   string, // browser ref ("e12"); refs from browser snapshots are strings
}

Act_Fill :: struct {
	ref:    u16,
	text:   string,
	submit: bool,
	sref:   string,
}

Act_Key :: struct {
	key:  string, // "Enter", "Escape", "Tab", "Backspace", "a", etc.
	mods: u8,     // 1=shift, 2=ctrl, 4=alt, 8=cmd
}

Act_Scroll :: struct {
	ref:    u16,
	dx, dy: f32,
	sref:   string,
}

Act_Swipe :: struct {
	x0, y0:      f32,
	x1, y1:      f32,
	duration_ms: u16,
}

Act_Wait_Idle :: struct {
	timeout_ms: u16,
	text:       string, // browser: wait until this text is on the page
}

// Browser navigation: a URL, or "back".
Act_Goto :: struct {
	url: string,
}

Action :: union {
	Act_Click,
	Act_Fill,
	Act_Key,
	Act_Scroll,
	Act_Swipe,
	Act_Wait_Idle,
	Act_Goto,
}

// ── Cursor Telemetry (120Hz GPU multiplayer cursors at ~0% idle CPU) ─────────

Motion_Kind :: enum u8 {
	Move,
	Click,
	Fill,
	Scroll,
	Swipe,
	Hide,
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

// Cursor colour when the agent's brand mark is monochrome (Codex, Pi, ...) or no tint was passed.
CURSOR_NEUTRAL_RGBA :: 0x059669FF // AGENT_PALETTE emerald

// "RRGGBB" or "#RRGGBB" -> 0xRRGGBBFF; 0 when empty or malformed.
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

// ── Small JSON Escaping Utility ──────────────────────────────────────────────

write_json_string :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		b := s[i]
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
	}
	strings.write_byte(sb, '"')
}
