package diri

// Native Phone Pane (`phone_pane.odin`)
//
// First-class `.Phone` split pane alongside `.Browser`, paired directly with Diri Computer Use
// (`diri-cua`) and the Reflex (`diri-reflex`) sidecar:
// - Discovers booted/shutdown iOS Simulators (`xcrun simctl list devices --json`) and live
//   iPhone Mirroring / Apple Device Hub windows (`CGWindowListCopyWindowInfo`) asynchronously.
// - Zero wasted CPU/GPU: pauses capture completely when hidden (0 fps), reuses a single Metal
//   atlas region via `diri_os_image_update_rgba`, skips GPU upload when frame FNV-1a hash is
//   unchanged, and shares incoming `cua_live` frames directly when an agent is driving the same
//   `sim:<udid>` or `mirror:<wid>` surface (zero double-capture).
// - Interact mode (default): click -> tap, drag/wheel -> touch swipe, typing -> text input, plus
//   Home / Back / Rotate controls.
// - Pin mode: click a coordinate or drag a region on the phone screen to drop a cropped PNG +
//   normalized coordinate context chip straight into the adjacent chat composer.
// - `<side-panes>` injection gives sibling chats the exact `sim:<udid>` / `mirror:<wid>`, screen
//   dimensions, orientation, Reflex readiness, and active Pin region.

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

MAX_PHONE_SESSIONS    :: 8
MAX_PHONE_DEVICES     :: 24
PHONE_FRAME_MAX_BYTES :: 960 * 960 * 4
PHONE_DISC_REFRESH_MS :: i64(5_000)

Phone_Pane_Device_Kind :: enum u8 {
	Simulator = 0,
	Mirror    = 1,
}

Phone_Pane_Device :: struct {
	kind:           Phone_Pane_Device_Kind,
	surface_id_buf: [96]u8,
	surface_id_len: int,
	udid_buf:       [64]u8,
	udid_len:       int,
	name_buf:       [96]u8,
	name_len:       int,
	runtime_buf:    [48]u8,
	runtime_len:    int,
	owner_buf:      [48]u8,
	owner_len:      int,
	window_id:      u32,
	pid:            i32,
	win_w:          f32,
	win_h:          f32,
	point_w:        int,
	point_h:        int,
	booted:         bool,
}

Phone_Window_Info :: struct {
	wid:       u32,
	pid:       i32,
	is_mirror: bool,
	owner_buf: [48]u8,
	owner_len: int,
	title_buf: [96]u8,
	title_len: int,
	w, h:      f32,
}

Phone_Interact_Mode :: enum u8 {
	Interact = 0,
	Pin      = 1,
}

Phone_Reflex_Status :: enum u8 {
	Unavailable   = 0,
	Not_Installed = 1,
	Ready         = 2,
	Driving       = 3,
}

Phone_Pin :: struct {
	active:     bool,
	is_region:  bool,
	nx, ny:     f32,
	nw, nh:     f32,
	dropped_at: f64,
}

Phone_Touch_Ripple :: struct {
	active:     bool,
	nx, ny:     f32,
	at:         f64,
	from_agent: bool,
}

Phone_Cadence_Input :: struct {
	visible:       bool,
	has_window:    bool,
	cua_active:    bool,
	last_input_at: f64,
	now_sec:       f64,
}

Phone_Toolbar_Geom :: struct {
	bar_r:      Rect,
	device_r:   Rect,
	reflex_r:   Rect,
	seg_r:      Rect,
	interact_r: Rect,
	pin_r:      Rect,
	back_r:     Rect,
	home_r:     Rect,
	rotate_r:   Rect,
	canvas_r:   Rect,
}

Phone_Toolbar_Action :: enum {
	None,
	Open_Device_Menu,
	Reflex_Click,
	Mode_Interact,
	Mode_Pin,
	Back,
	Home,
	Rotate,
	Open_Simulator,
}

Phone_Pane_State :: struct {
	slot_id:            int,
	device:             Phone_Pane_Device,
	has_device:         bool,
	mode:               Phone_Interact_Mode,
	landscape:          bool,

	pin:                Phone_Pin,
	pin_dragging:       bool,
	pin_drag_x0:        f32,
	pin_drag_y0:        f32,
	pin_drag_x1:        f32,
	pin_drag_y1:        f32,

	interact_dragging:  bool,
	drag_start_px:      f32,
	drag_start_py:      f32,
	drag_x0:            f32,
	drag_y0:            f32,
	drag_x1:            f32,
	drag_y1:            f32,

	ripple:             Phone_Touch_Ripple,
	visible_this_frame: bool,
	last_input_at:      f64,
	last_capture_ms:    i64,
	capture_in_flight:  i32, // atomic 0/1

	// Deep CUA & Reflex pairing state
	reflex_status:              Phone_Reflex_Status,
	reflex_connected:           bool, // true when ~/.diri-odin/reflex.sock is live
	reflex_capture_unsupported: i32,  // atomic 0/1: cached if daemon lacks reflex.frame
	reflex_warmed_wid:          u32,
	cua_driving:                bool,
	cua_action_buf:     [128]u8,
	cua_action_len:     int,
	cua_img_path_buf:   [256]u8,
	cua_img_path_len:   int,
	cua_last_step:      int,
	cua_last_ts_ms:     i64,
	cua_rim_alpha:      f32,
	cua_tap_nx:         f32,
	cua_tap_ny:         f32,
	has_cua_tap:        bool,

	// Reused RGBA frame buffer + single Metal atlas region
	frame_mu:           sync.Mutex,
	rgba_buf:           []u8,
	frame_w:            i32,
	frame_h:            i32,
	frame_hash:         u64,
	uploaded_hash:      u64,
	frame_dirty:        bool,
	has_frame:          bool,
	u0, v0, u1, v1:     f32,

	// Cached hit-test geometry from last draw
	geom:               Phone_Toolbar_Geom,
	screen_r:           Rect,
	empty_btn_r:        Rect,
}

Phone_Discovery_Cache :: struct {
	mu:            sync.Mutex,
	devices:       [MAX_PHONE_DEVICES]Phone_Pane_Device,
	count:         int,
	in_flight:     bool,
	scanned:       bool,
	last_scan_ms:  i64,
}

g_phone_disc: Phone_Discovery_Cache

// ── String Accessors ─────────────────────────────────────────────────────────

@(private = "file")
phone_buf_set :: proc(dst: []u8, src: string) -> int {
	n := min(len(src), len(dst))
	if n > 0 do copy(dst[:n], src[:n])
	return n
}

phone_device_surface_id :: proc(d: ^Phone_Pane_Device) -> string {
	if d == nil || d.surface_id_len <= 0 do return ""
	return string(d.surface_id_buf[:d.surface_id_len])
}

phone_device_udid :: proc(d: ^Phone_Pane_Device) -> string {
	if d == nil || d.udid_len <= 0 do return ""
	return string(d.udid_buf[:d.udid_len])
}

phone_device_name :: proc(d: ^Phone_Pane_Device) -> string {
	if d == nil || d.name_len <= 0 do return ""
	return string(d.name_buf[:d.name_len])
}

phone_device_runtime :: proc(d: ^Phone_Pane_Device) -> string {
	if d == nil || d.runtime_len <= 0 do return ""
	return string(d.runtime_buf[:d.runtime_len])
}

phone_device_owner :: proc(d: ^Phone_Pane_Device) -> string {
	if d == nil || d.owner_len <= 0 do return ""
	return string(d.owner_buf[:d.owner_len])
}

phone_pane_cua_action :: proc(pp: ^Phone_Pane_State) -> string {
	if pp == nil || pp.cua_action_len <= 0 do return ""
	return string(pp.cua_action_buf[:pp.cua_action_len])
}

phone_pane_display_title :: proc(pp: ^Phone_Pane_State, out_buf: []u8, fallback: string = "Phone") -> string {
	if pp != nil && pp.has_device {
		name := phone_device_name(&pp.device)
		if len(name) > 0 {
			n := min(len(name), len(out_buf))
			copy(out_buf[:n], name[:n])
			return string(out_buf[:n])
		}
	}
	n := min(len(fallback), len(out_buf))
	copy(out_buf[:n], fallback[:n])
	return string(out_buf[:n])
}

// ── Lifecycle ────────────────────────────────────────────────────────────────

phone_pane_init :: proc(pp: ^Phone_Pane_State, slot_id: int) {
	if pp == nil do return
	pp^ = Phone_Pane_State{
		slot_id       = slot_id,
		mode          = .Interact,
		last_input_at = -10.0,
		cua_tap_nx    = 0.5,
		cua_tap_ny    = 0.5,
	}
	phone_pane_refresh_reflex_local(pp)
}

phone_pane_destroy :: proc(pp: ^Phone_Pane_State) {
	if pp == nil do return
	// Spin briefly if a background capture is mid-copy (usually <5ms) so we never free live memory.
	for _ in 0 ..< 100 {
		if sync.atomic_load(&pp.capture_in_flight) == 0 do break
		time.sleep(2 * time.Millisecond)
	}
	sync.mutex_lock(&pp.frame_mu)
	if len(pp.rgba_buf) > 0 {
		delete(pp.rgba_buf)
		pp.rgba_buf = nil
	}
	pp.has_frame = false
	pp.frame_dirty = false
	sync.mutex_unlock(&pp.frame_mu)
	pp^ = Phone_Pane_State{slot_id = -1}
}

phone_pane_select_device :: proc(pp: ^Phone_Pane_State, dev: Phone_Pane_Device) {
	if pp == nil do return
	d := dev
	same := pp.has_device && phone_device_surface_id(&pp.device) == phone_device_surface_id(&d)
	pp.device = d
	pp.has_device = true
	if !same {
		pp.pin = {}
		pp.cua_driving = false
		pp.cua_action_len = 0
		pp.cua_img_path_len = 0
		pp.cua_last_step = 0
		pp.cua_last_ts_ms = 0
		pp.has_cua_tap = false
		pp.last_capture_ms = 0
		sync.atomic_store(&pp.reflex_capture_unsupported, 0)
		sync.mutex_lock(&pp.frame_mu)
		pp.frame_hash = 0
		pp.uploaded_hash = 0
		pp.has_frame = false
		pp.frame_dirty = false
		sync.mutex_unlock(&pp.frame_mu)
	}
	if dev.window_id > 0 && dev.window_id != pp.reflex_warmed_wid {
		phone_pane_warm_reflex_async(pp, dev.window_id, dev.pid)
	}
}

// ── Device Specs & Pure JSON Parsers ─────────────────────────────────────────

phone_default_points_for_device_type :: proc(device_type, name: string) -> (w, h: int) {
	s := strings.to_lower(len(device_type) > 0 ? device_type : name, context.temp_allocator)
	if strings.contains(s, "pro-max") || strings.contains(s, "pro max") {
		if strings.contains(s, "16") || strings.contains(s, "17") || strings.contains(s, "18") {
			return 440, 956
		}
		return 430, 932
	}
	if strings.contains(s, "plus") {
		return 430, 932
	}
	if strings.contains(s, "air") && strings.contains(s, "iphone") {
		return 420, 912
	}
	if strings.contains(s, "se") {
		return 375, 667
	}
	if strings.contains(s, "mini") {
		return 375, 812
	}
	if strings.contains(s, "ipad") {
		return 820, 1180
	}
	if strings.contains(s, "16-pro") || strings.contains(s, "17-pro") || strings.contains(s, "16 pro") || strings.contains(s, "17 pro") {
		return 402, 874
	}
	return 393, 852
}

phone_format_runtime_label :: proc(runtime_key: string, out_buf: []u8) -> string {
	// e.g. "com.apple.CoreSimulator.SimRuntime.iOS-27-0" -> "iOS 27.0"
	prefix := "com.apple.CoreSimulator.SimRuntime."
	s := runtime_key
	if strings.has_prefix(s, prefix) {
		s = s[len(prefix):]
	}
	if !strings.has_prefix(s, "iOS-") {
		return ""
	}
	ver := s[4:]
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "iOS ")
	for i in 0 ..< len(ver) {
		strings.write_byte(&sb, ver[i] == '-' ? '.' : ver[i])
	}
	res := strings.to_string(sb)
	n := phone_buf_set(out_buf, res)
	return string(out_buf[:n])
}

// Parses `xcrun simctl list devices --json` into available iOS simulators (booted first).
phone_parse_simctl_json :: proc(raw: string, out: []Phone_Pane_Device) -> int {
	if len(raw) == 0 || len(out) == 0 do return 0
	v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if err != .None do return 0
	root, is_root := v.(json.Object)
	if !is_root do return 0
	devs_obj, has_devs := root["devices"].(json.Object)
	if !has_devs do return 0

	n := 0
	for rt_key, rt_val in devs_obj {
		rt_buf: [48]u8
		rt_lbl := phone_format_runtime_label(rt_key, rt_buf[:])
		if len(rt_lbl) == 0 do continue // skip watchOS / tvOS / visionOS runtimes
		arr, is_arr := rt_val.(json.Array)
		if !is_arr do continue
		for item in arr {
			if n >= len(out) do break
			o, is_o := item.(json.Object)
			if !is_o do continue
			if !json_obj_bool(o, "isAvailable", true) do continue
			udid := strings.trim_space(json_obj_str(o, "udid", ""))
			name := strings.trim_space(json_obj_str(o, "name", ""))
			if len(udid) == 0 || len(name) == 0 do continue
			state := strings.trim_space(json_obj_str(o, "state", ""))
			dev_type := strings.trim_space(json_obj_str(o, "deviceTypeIdentifier", ""))

			d := Phone_Pane_Device{
				kind   = .Simulator,
				booted = strings.equal_fold(state, "Booted"),
			}
			d.udid_len = phone_buf_set(d.udid_buf[:], udid)
			d.name_len = phone_buf_set(d.name_buf[:], name)
			d.runtime_len = phone_buf_set(d.runtime_buf[:], rt_lbl)
			sid := fmt.tprintf("sim:%s", udid)
			d.surface_id_len = phone_buf_set(d.surface_id_buf[:], sid)
			d.point_w, d.point_h = phone_default_points_for_device_type(dev_type, name)
			out[n] = d
			n += 1
		}
	}

	// Stable insertion sort: booted simulators first, preserving discovery order within each group.
	for i := 1; i < n; i += 1 {
		key := out[i]
		j := i - 1
		for j >= 0 && !out[j].booted && key.booted {
			out[j + 1] = out[j]
			j -= 1
		}
		out[j + 1] = key
	}
	return n
}

@(private = "file")
phone_json_f32 :: proc(o: json.Object, key: string, fallback: f32) -> f32 {
	v, ok := o[key]
	if !ok do return fallback
	#partial switch n in v {
	case json.Float:   return f32(n)
	case json.Integer: return f32(n)
	}
	return fallback
}

// Parses JSON from `diri_os_phone_list_windows`.
phone_parse_windows_json :: proc(raw: string, out: []Phone_Window_Info) -> int {
	if len(raw) == 0 || len(out) == 0 do return 0
	v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if err != .None do return 0
	arr, is_arr := v.(json.Array)
	if !is_arr do return 0

	n := 0
	for item in arr {
		if n >= len(out) do break
		o, is_o := item.(json.Object)
		if !is_o do continue
		wid := u32(max(0, json_obj_i64(o, "wid", 0)))
		pid := i32(max(0, json_obj_i64(o, "pid", 0)))
		if wid == 0 || pid <= 0 do continue
		owner := strings.trim_space(json_obj_str(o, "owner", ""))
		title := strings.trim_space(json_obj_str(o, "title", ""))
		kind := strings.trim_space(json_obj_str(o, "kind", ""))
		w := phone_json_f32(o, "w", 0)
		h := phone_json_f32(o, "h", 0)

		w_info := Phone_Window_Info{
			wid       = wid,
			pid       = pid,
			is_mirror = kind == "mirror",
			w         = w,
			h         = h,
		}
		w_info.owner_len = phone_buf_set(w_info.owner_buf[:], owner)
		w_info.title_len = phone_buf_set(w_info.title_buf[:], title)
		out[n] = w_info
		n += 1
	}
	return n
}

// Merges mirrored iPhone windows (`mirror:<wid>`) and iOS Simulators (`sim:<udid>`), matching
// Simulator.app windows onto their corresponding booted simulator for fast native window capture.
phone_merge_devices :: proc(sims: []Phone_Pane_Device, wins: []Phone_Window_Info, out: []Phone_Pane_Device) -> int {
	n := 0

	// 1. Live mirrored iPhone / Device Hub windows first.
	for i in 0 ..< len(wins) {
		if n >= len(out) do break
		w := &wins[i]
		if !w.is_mirror do continue
		owner := string(w.owner_buf[:w.owner_len])
		title := string(w.title_buf[:w.title_len])
		lbl := len(title) > 0 ? title : (len(owner) > 0 ? owner : "iPhone Mirroring")
		d := Phone_Pane_Device{
			kind      = .Mirror,
			window_id = w.wid,
			pid       = w.pid,
			win_w     = w.w,
			win_h     = w.h,
			point_w   = 393,
			point_h   = 852,
			booted    = true,
		}
		d.name_len = phone_buf_set(d.name_buf[:], lbl)
		d.owner_len = phone_buf_set(d.owner_buf[:], owner)
		d.surface_id_len = phone_buf_set(d.surface_id_buf[:], fmt.tprintf("mirror:%d", w.wid))
		out[n] = d
		n += 1
	}

	// 2. Booted simulators (attaching matching Simulator.app window ID if present).
	for i in 0 ..< len(sims) {
		if n >= len(out) do break
		if !sims[i].booted do continue
		d := sims[i]
		dname := strings.to_lower(phone_device_name(&d), context.temp_allocator)
		for wi in 0 ..< len(wins) {
			w := &wins[wi]
			if w.is_mirror do continue
			wt := strings.to_lower(string(w.title_buf[:w.title_len]), context.temp_allocator)
			if len(dname) > 0 && strings.contains(wt, dname) {
				d.window_id = w.wid
				d.pid = w.pid
				d.win_w = w.w
				d.win_h = w.h
				d.owner_len = phone_buf_set(d.owner_buf[:], "Simulator")
				break
			}
		}
		// Fallback: if there is exactly one Simulator window and one booted sim, pair them.
		if d.window_id == 0 {
			sim_win_cnt := 0
			last_sim_w := -1
			for wi in 0 ..< len(wins) {
				if !wins[wi].is_mirror {
					sim_win_cnt += 1
					last_sim_w = wi
				}
			}
			booted_cnt := 0
			for si in 0 ..< len(sims) {
				if sims[si].booted do booted_cnt += 1
			}
			if sim_win_cnt == 1 && booted_cnt == 1 && last_sim_w >= 0 {
				w := &wins[last_sim_w]
				d.window_id = w.wid
				d.pid = w.pid
				d.win_w = w.w
				d.win_h = w.h
				d.owner_len = phone_buf_set(d.owner_buf[:], "Simulator")
			}
		}
		out[n] = d
		n += 1
	}

	// 3. Up to 8 shutdown simulators so users can boot a favorite in one click.
	shut_added := 0
	for i in 0 ..< len(sims) {
		if n >= len(out) || shut_added >= 8 do break
		if sims[i].booted do continue
		out[n] = sims[i]
		n += 1
		shut_added += 1
	}
	return n
}

// ── Window Canvas Crop, Aspect Fitting, Coordinate & Swipe Math ──────────────

// Strips Device Hub sidebar/toolbar and Simulator.app titlebar so only the live phone screen
// enters the Metal texture (matching `diri-odin/cua/src/drivers.odin`).
phone_window_crop_rect :: proc(owner: string, win_w, win_h: f32) -> (cx, cy, cw, ch: f32) {
	if strings.equal_fold(owner, "Device Hub") {
		if win_w > win_h * 0.85 {
			// Device Hub with left sidebar visible
			return 0.24, 0.068, 0.74, 0.872
		}
		return 0.02, 0.068, 0.96, 0.872
	}
	if strings.equal_fold(owner, "iPhone Mirroring") || strings.equal_fold(owner, "ScreenContinuity") {
		return 0.0, 0.035, 1.0, 0.965
	}
	if strings.equal_fold(owner, "Simulator") {
		// Strip macOS Simulator.app window titlebar (~28pt at top)
		top_frac := (win_h > 100.0) ? clamp(f32(28.0) / win_h, 0.02, 0.08) : f32(0.035)
		return 0.0, top_frac, 1.0, 1.0 - top_frac
	}
	return 0.0, 0.0, 1.0, 1.0
}

// Fits the phone screen centered inside `canvas`, preserving exact aspect ratio and clamping
// gracefully on narrow splits.
phone_compute_viewport_rect :: proc(
	canvas: Rect,
	src_w, src_h: f32,
	landscape: bool,
) -> Rect {
	if canvas.w <= 4.0 || canvas.h <= 4.0 do return {}
	aw := src_w > 1.0 ? src_w : f32(393.0)
	ah := src_h > 1.0 ? src_h : f32(852.0)
	if landscape && aw < ah {
		aw, ah = ah, aw
	} else if !landscape && aw > ah {
		aw, ah = ah, aw
	}
	aspect := aw / max(1.0, ah)

	pad_x := min(f32(20.0), canvas.w * 0.06)
	pad_y := min(f32(20.0), canvas.h * 0.05)
	avail_w := max(40.0, canvas.w - pad_x * 2.0)
	avail_h := max(60.0, canvas.h - pad_y * 2.0)

	w := avail_w
	h := w / aspect
	if h > avail_h {
		h = avail_h
		w = h * aspect
	}
	x := math.round(canvas.x + (canvas.w - w) * 0.5)
	y := math.round(canvas.y + (canvas.h - h) * 0.5)
	return Rect{x, y, math.round(w), math.round(h)}
}

phone_screen_to_norm :: proc(screen_r: Rect, mx, my: f32) -> (nx, ny: f32, inside: bool) {
	if screen_r.w <= 1.0 || screen_r.h <= 1.0 || !rect_contains(screen_r, mx, my) {
		return 0, 0, false
	}
	nx = clamp((mx - screen_r.x) / screen_r.w, 0.0, 1.0)
	ny = clamp((my - screen_r.y) / screen_r.h, 0.0, 1.0)
	return nx, ny, true
}

// Computes the normalized crop rectangle for a Pin point or dragged Pin region.
phone_pin_crop_rect :: proc(pin: Phone_Pin) -> (nx, ny, nw, nh: f32) {
	if pin.is_region && pin.nw >= 0.02 && pin.nh >= 0.02 {
		x0 := clamp(pin.nx, 0.0, 0.96)
		y0 := clamp(pin.ny, 0.0, 0.96)
		w := clamp(pin.nw, 0.04, 1.0 - x0)
		h := clamp(pin.nh, 0.04, 1.0 - y0)
		return x0, y0, w, h
	}
	// Point pin: generous context crop around the pinned coordinate so the agent sees surrounding UI.
	cw: f32 = 0.44
	ch: f32 = 0.24
	x0 := clamp(pin.nx - cw * 0.5, 0.0, 1.0 - cw)
	y0 := clamp(pin.ny - ch * 0.5, 0.0, 1.0 - ch)
	return x0, y0, cw, ch
}

// Translates mouse wheel / trackpad scroll deltas into a natural touch swipe inside [0..1] phone
// coordinates (mirrors `iphone_mirror_scroll_coords` in `diri-odin/cua/src/drivers.odin`).
phone_swipe_from_scroll :: proc(dx, dy: f32) -> (x0, y0, x1, y1: f32) {
	if abs(dx) > abs(dy) {
		span := clamp(abs(dx) / 180.0, f32(0.16), f32(0.36))
		half := span * 0.5
		if dx > 0 {
			return clamp(0.5 + half, 0.12, 0.88), 0.5, clamp(0.5 - half, 0.12, 0.88), 0.5
		}
		return clamp(0.5 - half, 0.12, 0.88), 0.5, clamp(0.5 + half, 0.12, 0.88), 0.5
	}
	span := clamp(abs(dy) / 180.0, f32(0.20), f32(0.46))
	half := span * 0.5
	// Positive dy (scroll down) drags finger upward (y0 > y1).
	if dy >= 0 {
		return 0.5, clamp(0.5 + half, 0.18, 0.84), 0.5, clamp(0.5 - half, 0.14, 0.82)
	}
	return 0.5, clamp(0.5 - half, 0.14, 0.82), 0.5, clamp(0.5 + half, 0.18, 0.84)
}

// Adaptive frame cadence state machine (returns 0 when paused/hidden so zero CPU/GPU is spent).
phone_cadence_interval_ms :: proc(c: Phone_Cadence_Input) -> i64 {
	if !c.visible do return 0
	if c.cua_active do return 50 // ~20 fps while agent is driving
	active_user := c.now_sec - c.last_input_at >= 0 && c.now_sec - c.last_input_at < 1.5
	if active_user {
		return c.has_window ? 50 : 120
	}
	return c.has_window ? 500 : 750
}

// ── Pin Context Formatting & `<side-panes>` Summary ──────────────────────────

phone_format_pin_quote :: proc(
	dev: ^Phone_Pane_Device,
	pin: Phone_Pin,
	reflex_ready: bool,
	allocator := context.temp_allocator,
) -> (quote_md: string, source_label: string) {
	if dev == nil || !pin.active do return "", ""
	name := phone_device_name(dev)
	if len(name) == 0 do name = "Phone"
	sid := phone_device_surface_id(dev)
	source_label = strings.clone(name, allocator)

	sb := strings.builder_make(allocator)
	if pin.is_region && pin.nw >= 0.02 && pin.nh >= 0.02 {
		fmt.sbprintf(&sb, "Phone: %s", name)
		if len(sid) > 0 do fmt.sbprintf(&sb, " · %s", sid)
		fmt.sbprintf(&sb, " region (%.2f, %.2f, %.2f×%.2f)", pin.nx, pin.ny, pin.nw, pin.nh)
	} else {
		fmt.sbprintf(&sb, "Phone: %s", name)
		if len(sid) > 0 do fmt.sbprintf(&sb, " · %s", sid)
		fmt.sbprintf(&sb, " (%.2f, %.2f)", pin.nx, pin.ny)
	}
	if reflex_ready {
		strings.write_string(&sb, " · reflex ready")
	}
	return strings.to_string(sb), source_label
}

// Formats the concise `<side-panes>` line for a Phone pane sitting beside a chat or terminal.
phone_side_pane_line :: proc(pp: ^Phone_Pane_State, rel: string, sb: ^strings.Builder) {
	fmt.sbprintf(sb, "Phone (%s)", rel)
	if pp == nil || !pp.has_device {
		strings.write_string(sb, ": no phone open")
		return
	}
	d := &pp.device
	name := phone_device_name(d)
	if len(name) == 0 do name = "Phone"
	sid := phone_device_surface_id(d)
	w := pp.landscape ? max(d.point_w, d.point_h) : min(d.point_w, d.point_h)
	h := pp.landscape ? min(d.point_w, d.point_h) : max(d.point_w, d.point_h)
	if w <= 0 || h <= 0 {
		w, h = pp.landscape ? 852 : 393, pp.landscape ? 393 : 852
	}
	orient := pp.landscape ? "landscape" : "portrait"

	fmt.sbprintf(sb, ": %s", name)
	if len(sid) > 0 {
		fmt.sbprintf(sb, " · %s", sid)
	}
	fmt.sbprintf(sb, " (%dx%d, %s)", w, h, orient)
	if pp.reflex_status == .Ready || pp.reflex_status == .Driving {
		strings.write_string(sb, " · reflex ready")
	}
	if pp.pin.active {
		if pp.pin.is_region && pp.pin.nw >= 0.02 && pp.pin.nh >= 0.02 {
			fmt.sbprintf(sb, " · pinned region (%.2f, %.2f, %.2f×%.2f)", pp.pin.nx, pp.pin.ny, pp.pin.nw, pp.pin.nh)
		} else {
			fmt.sbprintf(sb, " · pinned (%.2f, %.2f)", pp.pin.nx, pp.pin.ny)
		}
	}
}

// Writes structured JSON fields for `diri_whoami`'s `side_panes` payload.
phone_side_pane_json_fields :: proc(pp: ^Phone_Pane_State, sb: ^strings.Builder) {
	if pp == nil || !pp.has_device {
		strings.write_string(sb, `,"connected":false`)
		return
	}
	d := &pp.device
	w := pp.landscape ? max(d.point_w, d.point_h) : min(d.point_w, d.point_h)
	h := pp.landscape ? min(d.point_w, d.point_h) : max(d.point_w, d.point_h)
	if w <= 0 || h <= 0 {
		w, h = pp.landscape ? 852 : 393, pp.landscape ? 393 : 852
	}
	strings.write_string(sb, `,"connected":true,"device":`)
	json_write_str(sb, phone_device_name(d))
	strings.write_string(sb, `,"surface_id":`)
	json_write_str(sb, phone_device_surface_id(d))
	strings.write_string(sb, `,"source":`)
	json_write_str(sb, d.kind == .Mirror ? "mirror" : "simulator")
	fmt.sbprintf(sb, `,"width":%d,"height":%d,"orientation":"%s","reflex_ready":%v`,
		w, h, pp.landscape ? "landscape" : "portrait",
		pp.reflex_status == .Ready || pp.reflex_status == .Driving,
	)
	if pp.pin.active {
		fmt.sbprintf(sb, `,"pin":{{"region":%v,"x":%.4f,"y":%.4f,"w":%.4f,"h":%.4f}}`,
			pp.pin.is_region, pp.pin.nx, pp.pin.ny, pp.pin.nw, pp.pin.nh)
	}
}

// Extracts normalized [0..1] tap coordinates from a CUA live action description
// (e.g. `Tapped (0.42, 0.68)`, `click 0.50,0.72`, `tap x=0.35 y=0.81`).
phone_parse_action_coords :: proc(action: string) -> (nx, ny: f32, ok: bool) {
	if len(action) == 0 do return 0, 0, false
	vals: [2]f32
	vn := 0
	i := 0
	for i < len(action) && vn < 2 {
		c := action[i]
		if c >= '0' && c <= '9' {
			start := i
			has_dot := false
			for i < len(action) {
				ch := action[i]
				if ch >= '0' && ch <= '9' {
					i += 1
				} else if ch == '.' && !has_dot {
					has_dot = true
					i += 1
				} else {
					break
				}
			}
			if has_dot {
				if f, fok := strconv.parse_f32(action[start:i]); fok && f >= 0.0 && f <= 1.0 {
					vals[vn] = f
					vn += 1
				}
			}
		} else {
			i += 1
		}
	}
	if vn == 2 do return vals[0], vals[1], true
	return 0, 0, false
}

// Parses a JSON-RPC reply from `reflex.frame` on `~/.diri-odin/reflex.sock`.
phone_parse_reflex_frame_response :: proc(
	resp: string,
	allocator := context.temp_allocator,
) -> (image_path: string, jpeg_b64: string, unsupported: bool, ok: bool) {
	if len(resp) == 0 do return "", "", false, false
	v, err := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	if err != .None do return "", "", false, false
	root, is_root := v.(json.Object)
	if !is_root do return "", "", false, false
	if err_obj, has_err := root["error"].(json.Object); has_err {
		code := json_obj_i64(err_obj, "code", 0)
		if code == -32601 do return "", "", true, false
		return "", "", false, false
	}
	res, has_res := root["result"].(json.Object)
	if !has_res do return "", "", false, false
	p := strings.trim_space(json_obj_str(res, "image_path", ""))
	if len(p) == 0 do p = strings.trim_space(json_obj_str(res, "frame_path", ""))
	b64 := strings.trim_space(json_obj_str(res, "jpeg_b64", ""))
	if len(b64) == 0 do b64 = strings.trim_space(json_obj_str(res, "png_b64", ""))
	if len(p) == 0 && len(b64) == 0 do return "", "", false, false
	return strings.clone(p, allocator), strings.clone(b64, allocator), false, true
}

// ── Reflex Lazy Status & Warmup (never runs on app startup!) ─────────────────

phone_pane_refresh_reflex_local :: proc(pp: ^Phone_Pane_State) {
	if pp == nil do return
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		pp.reflex_status = .Unavailable
		pp.reflex_connected = false
	} else {
		sock := reflex_default_socket_path(context.temp_allocator)
		pp.reflex_connected = len(sock) > 0 && os.exists(sock)
		if pp.cua_driving {
			pp.reflex_status = .Driving
			return
		}
		if pp.reflex_connected {
			pp.reflex_status = .Ready
			return
		}
		if _, found := reflex_sidecar_discover_binary("", context.temp_allocator); found {
			pp.reflex_status = .Ready
		} else {
			pp.reflex_status = .Not_Installed
		}
	}
}

@(private = "file")
Phone_Reflex_Warm_Job :: struct {
	wid: u32,
	pid: i32,
}

// Lazily pre-warms `diri-reflex` for a live phone window ONLY when a Phone pane is actually open.
phone_pane_warm_reflex_async :: proc(pp: ^Phone_Pane_State, wid: u32, pid: i32) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) || ODIN_TEST {
		return
	} else {
		if pp == nil || wid == 0 || pid <= 0 do return
		if pp.reflex_status != .Ready && pp.reflex_status != .Driving do return
		pp.reflex_warmed_wid = wid
		job := new(Phone_Reflex_Warm_Job)
		job^ = Phone_Reflex_Warm_Job{wid = wid, pid = pid}
		th := thread.create_and_start_with_poly_data(job, proc(j: ^Phone_Reflex_Warm_Job) {
			context = runtime.default_context()
			defer free(j)
			sock := reflex_default_socket_path(context.temp_allocator)
			if len(sock) == 0 do return
			// Only warm if daemon is already listening or binary is installed locally.
			if !os.exists(sock) {
				if bin, ok := reflex_sidecar_discover_binary("", context.temp_allocator); ok {
					_ = reflex_spawn_daemon_detached(bin, sock)
					for _ in 0 ..< 16 {
						time.sleep(50 * time.Millisecond)
						if os.exists(sock) do break
					}
				}
			}
			if os.exists(sock) {
				params := fmt.tprintf(`{{"window_id":%d,"pid":%d}}`, j.wid, j.pid)
				_, _ = reflex_rpc_call("reflex.session_open", params, sock, context.temp_allocator)
			}
		}, self_cleanup = true)
		if th == nil do free(job)
	}
}

// ── Async Device Discovery ───────────────────────────────────────────────────

phone_discovery_refresh_async :: proc(force := false) {
	when !HAS_PHONE_PANE || ODIN_TEST {
		return
	} else {
		now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
		sync.mutex_lock(&g_phone_disc.mu)
		if g_phone_disc.in_flight || (!force && g_phone_disc.scanned && now_ms - g_phone_disc.last_scan_ms < PHONE_DISC_REFRESH_MS) {
			sync.mutex_unlock(&g_phone_disc.mu)
			return
		}
		g_phone_disc.in_flight = true
		sync.mutex_unlock(&g_phone_disc.mu)

		th := thread.create_and_start(proc() {
			context = runtime.default_context()
			defer {
				sync.mutex_lock(&g_phone_disc.mu)
				g_phone_disc.in_flight = false
				g_phone_disc.scanned = true
				g_phone_disc.last_scan_ms = time.to_unix_nanoseconds(time.now()) / 1_000_000
				sync.mutex_unlock(&g_phone_disc.mu)
				diri_os_request_render()
			}

			// 1. Fast CoreGraphics live window discovery (iPhone Mirroring / Device Hub / Simulator.app)
			wbuf: [8192]u8
			wn_bytes := diri_os_phone_list_windows(raw_data(wbuf[:]), i32(len(wbuf)))
			wins: [16]Phone_Window_Info
			wn := 0
			if wn_bytes > 0 {
				wn = phone_parse_windows_json(string(wbuf[:wn_bytes]), wins[:])
			}

			// 2. iOS Simulators via `xcrun simctl list devices --json`
			sims: [MAX_PHONE_DEVICES]Phone_Pane_Device
			sn := 0
			st, stdout, _, err := proc_exec(
				os.Process_Desc{command = {"xcrun", "simctl", "list", "devices", "--json"}},
				context.temp_allocator,
			)
			if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 0 {
				sn = phone_parse_simctl_json(string(stdout), sims[:])
			}

			merged: [MAX_PHONE_DEVICES]Phone_Pane_Device
			mn := phone_merge_devices(sims[:sn], wins[:wn], merged[:])

			sync.mutex_lock(&g_phone_disc.mu)
			for i in 0 ..< mn do g_phone_disc.devices[i] = merged[i]
			g_phone_disc.count = mn
			sync.mutex_unlock(&g_phone_disc.mu)
		}, self_cleanup = true)
		if th == nil {
			sync.mutex_lock(&g_phone_disc.mu)
			g_phone_disc.in_flight = false
			sync.mutex_unlock(&g_phone_disc.mu)
		}
	}
}

phone_discovery_snapshot :: proc(out: []Phone_Pane_Device) -> int {
	sync.mutex_lock(&g_phone_disc.mu)
	defer sync.mutex_unlock(&g_phone_disc.mu)
	n := min(g_phone_disc.count, len(out))
	for i in 0 ..< n do out[i] = g_phone_disc.devices[i]
	return n
}

// ── Background Frame Capture (3-Tier Source Hierarchy) ───────────────────────

@(private = "file")
Phone_Capture_Job :: struct {
	pp:            ^Phone_Pane_State,
	kind:          Phone_Pane_Device_Kind,
	wid:           u32,
	owner:         string,
	udid:          string,
	win_w, win_h:  f32,
	cua_img_path:  string,
	prev_hash:     u64,
}

@(private = "file")
phone_pane_start_capture_async :: proc(pp: ^Phone_Pane_State, cua_img_path: string) {
	when !HAS_PHONE_PANE {
		return
	} else {
		if pp == nil || !pp.has_device do return
		if _, swapped := sync.atomic_compare_exchange_strong(&pp.capture_in_flight, 0, 1); !swapped do return

		d := &pp.device
		job := new(Phone_Capture_Job)
		job^ = Phone_Capture_Job{
			pp           = pp,
			kind         = d.kind,
			wid          = d.window_id,
			owner        = strings.clone(phone_device_owner(d)),
			udid         = strings.clone(phone_device_udid(d)),
			win_w        = d.win_w,
			win_h        = d.win_h,
			cua_img_path = strings.clone(cua_img_path),
			prev_hash    = pp.frame_hash,
		}
		th := thread.create_and_start_with_poly_data(job, proc(j: ^Phone_Capture_Job) {
			context = runtime.default_context()
			defer {
				sync.atomic_store(&j.pp.capture_in_flight, 0)
				delete(j.owner)
				delete(j.udid)
				delete(j.cua_img_path)
				free(j)
			}

			tmp := make([]u8, PHONE_FRAME_MAX_BYTES)
			defer delete(tmp)

			w, h: i32
			new_hash: u64
			rc: i32 = 0

			// Tier 1: Reuse live CUA / Reflex frame image directly (zero double-capture!)
			if len(j.cua_img_path) > 0 {
				if raw, rerr := os.read_entire_file_from_path(j.cua_img_path, context.temp_allocator); rerr == nil && len(raw) > 16 {
					rc = diri_os_phone_decode_bytes(
						raw_data(raw), i32(len(raw)),
						raw_data(tmp), i32(len(tmp)),
						&w, &h, j.prev_hash, &new_hash,
					)
				}
			}

			// Tier 2: Reflex sidecar fast frame path when `~/.diri-odin/reflex.sock` is live
			when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
				if rc == 0 && j.wid > 0 && sync.atomic_load(&j.pp.reflex_capture_unsupported) == 0 {
					sock := reflex_default_socket_path(context.temp_allocator)
					if len(sock) > 0 && os.exists(sock) {
						params := fmt.tprintf(`{{"window_id":%d}}`, j.wid)
						if resp, rok := reflex_rpc_call("reflex.frame", params, sock, context.temp_allocator); rok && len(resp) > 0 {
							fpath, b64, unsup, fok := phone_parse_reflex_frame_response(resp, context.temp_allocator)
							if unsup {
								sync.atomic_store(&j.pp.reflex_capture_unsupported, 1)
							} else if fok {
								if len(fpath) > 0 {
									if raw, rerr := os.read_entire_file_from_path(fpath, context.temp_allocator); rerr == nil && len(raw) > 16 {
										rc = diri_os_phone_decode_bytes(
											raw_data(raw), i32(len(raw)),
											raw_data(tmp), i32(len(tmp)),
											&w, &h, j.prev_hash, &new_hash,
										)
									}
								} else if len(b64) > 16 {
									if dec, derr := base64.decode(b64, allocator = context.temp_allocator); derr == nil && len(dec) > 16 {
										rc = diri_os_phone_decode_bytes(
											raw_data(dec), i32(len(dec)),
											raw_data(tmp), i32(len(tmp)),
											&w, &h, j.prev_hash, &new_hash,
										)
									}
								}
							}
						}
					}
				}
			}

			// Tier 3a: Direct CoreGraphics window capture cropped to phone canvas
			if rc == 0 && j.wid > 0 {
				cx, cy, cw, ch := phone_window_crop_rect(j.owner, j.win_w, j.win_h)
				rc = diri_os_phone_capture_window(
					j.wid, cx, cy, cw, ch,
					raw_data(tmp), i32(len(tmp)),
					&w, &h, j.prev_hash, &new_hash,
				)
			}

			// Tier 3b: Headless booted iOS Simulator fallback (`xcrun simctl io <udid> screenshot`)
			if rc == 0 && j.kind == .Simulator && len(j.udid) > 0 {
				st, stdout, _, err := proc_exec(
					os.Process_Desc{command = {"xcrun", "simctl", "io", j.udid, "screenshot", "--type=jpeg", "-"}},
					context.temp_allocator,
				)
				if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 16 {
					rc = diri_os_phone_decode_bytes(
						raw_data(stdout), i32(len(stdout)),
						raw_data(tmp), i32(len(tmp)),
						&w, &h, j.prev_hash, &new_hash,
					)
				}
			}

			if rc == 1 && w > 0 && h > 0 {
				need := int(w) * int(h) * 4
				if need <= len(tmp) {
					sync.mutex_lock(&j.pp.frame_mu)
					if len(j.pp.rgba_buf) < need {
						delete(j.pp.rgba_buf)
						j.pp.rgba_buf = make([]u8, need)
					}
					copy(j.pp.rgba_buf[:need], tmp[:need])
					j.pp.frame_w = w
					j.pp.frame_h = h
					j.pp.frame_hash = new_hash
					j.pp.frame_dirty = true
					j.pp.has_frame = true
					sync.mutex_unlock(&j.pp.frame_mu)
					diri_os_request_render()
				}
			}
		}, self_cleanup = true)
		if th == nil {
			sync.atomic_store(&pp.capture_in_flight, 0)
			delete(job.owner)
			delete(job.udid)
			delete(job.cua_img_path)
			free(job)
		}
	}
}

// Uploads a dirty RGBA frame into the pane's reused single Metal atlas region on the main thread.
phone_pane_sync_gpu_texture :: proc(pp: ^Phone_Pane_State) -> bool {
	if pp == nil do return false
	sync.mutex_lock(&pp.frame_mu)
	defer sync.mutex_unlock(&pp.frame_mu)
	if !pp.has_frame || pp.frame_w <= 0 || pp.frame_h <= 0 || len(pp.rgba_buf) < int(pp.frame_w) * int(pp.frame_h) * 4 {
		return false
	}
	if !pp.frame_dirty && pp.uploaded_hash == pp.frame_hash && pp.u1 > pp.u0 && pp.v1 > pp.v0 {
		return true
	}
	key := fmt.tprintf("phone://slot/%d", pp.slot_id)
	u0, v0, u1, v1: f32
	if diri_os_image_update_rgba(
		strings.clone_to_cstring(key, context.temp_allocator),
		raw_data(pp.rgba_buf),
		pp.frame_w, pp.frame_h,
		&u0, &v0, &u1, &v1,
	) == 1 {
		pp.u0, pp.v0, pp.u1, pp.v1 = u0, v0, u1, v1
		pp.uploaded_hash = pp.frame_hash
		pp.frame_dirty = false
		return true
	}
	return false
}

// Per-frame tick called from `main.odin` for all active Phone pane slots.
// Zero work when hidden; auto-selects the first booted phone when discovered; shares `cua_live`.
phone_panes_tick :: proc(app: ^App_State, dt: f32) -> bool {
	if app == nil do return false
	any_used := false
	any_vis := false
	for i in 0 ..< MAX_PHONE_SESSIONS {
		if app.phone_used[i] {
			any_used = true
			if app.phones[i].visible_this_frame do any_vis = true
		}
	}
	if !any_used do return false
	if any_vis do phone_discovery_refresh_async(false)

	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	want_anim := false

	disc_buf: [MAX_PHONE_DEVICES]Phone_Pane_Device
	disc_n := phone_discovery_snapshot(disc_buf[:])

	for i in 0 ..< MAX_PHONE_SESSIONS {
		if !app.phone_used[i] do continue
		pp := &app.phones[i]

		// Auto-select first live/booted phone if pane has none yet, or refresh window_id on selected device.
		if !pp.has_device && disc_n > 0 {
			for di in 0 ..< disc_n {
				if disc_buf[di].booted {
					phone_pane_select_device(pp, disc_buf[di])
					phone_pane_sync_agent_title(app, i)
					break
				}
			}
		} else if pp.has_device && disc_n > 0 {
			cur_sid := phone_device_surface_id(&pp.device)
			for di in 0 ..< disc_n {
				if phone_device_surface_id(&disc_buf[di]) == cur_sid {
					pp.device.window_id = disc_buf[di].window_id
					pp.device.pid = disc_buf[di].pid
					pp.device.win_w = disc_buf[di].win_w
					pp.device.win_h = disc_buf[di].win_h
					pp.device.booted = disc_buf[di].booted
					break
				}
			}
		}

		// Pair with live CUA / Reflex telemetry for this exact surface (zero double-capture!).
		cua_img := ""
		if pp.has_device {
			sid := phone_device_surface_id(&pp.device)
			if frame, active, ok := cua_live_latest_for_surface(sid, context.temp_allocator); ok {
				pp.cua_driving = active
				pp.cua_action_len = phone_buf_set(pp.cua_action_buf[:], frame.action)
				if active && len(frame.image_path) > 0 {
					cua_img = frame.image_path
				}
				if active && (frame.step != pp.cua_last_step || frame.ts_ms != pp.cua_last_ts_ms) {
					pp.cua_last_step = frame.step
					pp.cua_last_ts_ms = frame.ts_ms
					pp.cua_img_path_len = phone_buf_set(pp.cua_img_path_buf[:], frame.image_path)
					if tx, ty, tok := phone_parse_action_coords(frame.action); tok {
						pp.cua_tap_nx = tx
						pp.cua_tap_ny = ty
						pp.has_cua_tap = true
					}
					pp.ripple = Phone_Touch_Ripple{
						active     = true,
						nx         = pp.cua_tap_nx,
						ny         = pp.cua_tap_ny,
						at         = app.elapsed_sec,
						from_agent = true,
					}
					pp.last_capture_ms = 0 // ingest updated CUA frame immediately
				}
			} else {
				pp.cua_driving = false
			}
		} else {
			pp.cua_driving = false
		}

		phone_pane_refresh_reflex_local(pp)

		// Smoothly fade the motivated agent edge rim in/out.
		target_rim: f32 = pp.cua_driving ? 1.0 : 0.0
		if abs(pp.cua_rim_alpha - target_rim) > 0.01 {
			speed: f32 = pp.cua_driving ? 8.0 : 4.0
			pp.cua_rim_alpha += (target_rim - pp.cua_rim_alpha) * min(1.0, dt * speed)
			want_anim = true
		} else {
			pp.cua_rim_alpha = target_rim
		}

		// Ripple decay (0.45s crisp feedback)
		if pp.ripple.active {
			if app.elapsed_sec - pp.ripple.at > 0.45 {
				pp.ripple.active = false
			} else {
				want_anim = true
			}
		}

		// Adaptive capture cadence (0 ms = hidden -> paused completely!).
		interval := phone_cadence_interval_ms(Phone_Cadence_Input{
			visible       = pp.visible_this_frame,
			has_window    = pp.has_device && pp.device.window_id > 0,
			cua_active    = pp.cua_driving,
			last_input_at = pp.last_input_at,
			now_sec       = app.elapsed_sec,
		})
		if interval > 0 && pp.has_device && pp.device.booted {
			if pp.last_capture_ms == 0 || now_ms - pp.last_capture_ms >= interval {
				pp.last_capture_ms = now_ms
				phone_pane_start_capture_async(pp, cua_img)
			}
			// Keep scheduling gentle redraws while visible so the live screen updates smoothly.
			diri_os_request_render_after(f64(interval))
		}

		// Reset visibility flag; draw pass sets it true for panes actually drawn this frame.
		pp.visible_this_frame = false
	}
	return want_anim
}

phone_pane_sync_agent_title :: proc(app: ^App_State, slot: int) {
	if app == nil || slot < 0 || slot >= MAX_PHONE_SESSIONS || !app.phone_used[slot] do return
	pp := &app.phones[slot]
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if ps, ok := row_phone_slot(a); ok && ps == slot && !a.named {
			tbuf: [128]u8
			lbl := phone_pane_display_title(pp, tbuf[:])
			a.title_len = phone_buf_set(a.title_buf[:], lbl)
			break
		}
	}
}

// ── Async Device Input & Actions (Never Block UI Thread) ─────────────────────

@(private = "file")
Phone_Action_Kind :: enum u8 {
	Tap,
	Swipe,
	Text,
	Home,
	Back,
	Rotate,
	Boot_Sim,
	Open_Simulator,
}

@(private = "file")
Phone_Action_Job :: struct {
	kind:       Phone_Action_Kind,
	dev_kind:   Phone_Pane_Device_Kind,
	surface_id: string,
	udid:       string,
	owner:      string,
	wid:        u32,
	win_w:      f32,
	win_h:      f32,
	x0, y0:     f32,
	x1, y1:     f32,
	text:       string,
	cua_bin:    string,
	sock_path:  string,
}

@(private = "file")
phone_dispatch_action_async :: proc(app: ^App_State, pp: ^Phone_Pane_State, kind: Phone_Action_Kind, x0, y0, x1, y1: f32, text: string = "") {
	when !HAS_PHONE_PANE {
		return
	} else {
		if pp != nil {
			pp.last_input_at = app != nil ? app.elapsed_sec : 0
			pp.last_capture_ms = 0 // capture immediately after action for snappy feedback
		}
		cua_bin, _ := computer_use_discover_binary("", context.temp_allocator)
		sock := app != nil ? app.client.sock_path : ""
		job := new(Phone_Action_Job)
		job^ = Phone_Action_Job{
			kind      = kind,
			x0        = clamp(x0, 0.01, 0.99),
			y0        = clamp(y0, 0.01, 0.99),
			x1        = clamp(x1, 0.01, 0.99),
			y1        = clamp(y1, 0.01, 0.99),
			text      = strings.clone(text),
			cua_bin   = strings.clone(cua_bin),
			sock_path = strings.clone(sock),
		}
		if pp != nil && pp.has_device {
			d := &pp.device
			job.dev_kind = d.kind
			job.surface_id = strings.clone(phone_device_surface_id(d))
			job.udid = strings.clone(phone_device_udid(d))
			job.owner = strings.clone(phone_device_owner(d))
			job.wid = d.window_id
			job.win_w = d.win_w
			job.win_h = d.win_h
		}
		th := thread.create_and_start_with_poly_data(job, proc(j: ^Phone_Action_Job) {
			context = runtime.default_context()
			defer {
				delete(j.surface_id)
				delete(j.udid)
				delete(j.owner)
				delete(j.text)
				delete(j.cua_bin)
				delete(j.sock_path)
				free(j)
			}

			// Map phone-relative [0..1] coordinates into full window coordinates when posting directly.
			map_pt :: proc(j: ^Phone_Action_Job, px, py: f32) -> (f32, f32) {
				cx, cy, cw, ch := phone_window_crop_rect(j.owner, j.win_w, j.win_h)
				return clamp(cx + px * cw, 0.01, 0.99), clamp(cy + py * ch, 0.01, 0.99)
			}

			run_cua :: proc(j: ^Phone_Action_Job, actions_json: string) -> bool {
				if len(j.cua_bin) == 0 || len(j.surface_id) == 0 do return false
				args := fmt.tprintf(`{{"surface":%q,"actions":[%s]}}`, j.surface_id, actions_json)
				st, _, _, err := proc_exec(os.Process_Desc{command = {j.cua_bin, "call", "cua_act", args}}, context.temp_allocator)
				return err == nil && st.exited && st.exit_code == 0
			}

			switch j.kind {
			case .Tap:
				if !run_cua(j, fmt.tprintf(`{{"op":"click","x":%.4f,"y":%.4f}}`, j.x0, j.y0)) && j.wid > 0 {
					wx, wy := map_pt(j, j.x0, j.y0)
					_ = diri_os_phone_post_click(j.wid, wx, wy)
				}
			case .Swipe:
				if !run_cua(j, fmt.tprintf(`{{"op":"swipe","x0":%.4f,"y0":%.4f,"x1":%.4f,"y1":%.4f,"duration_ms":220}}`, j.x0, j.y0, j.x1, j.y1)) && j.wid > 0 {
					wx0, wy0 := map_pt(j, j.x0, j.y0)
					wx1, wy1 := map_pt(j, j.x1, j.y1)
					_ = diri_os_phone_post_swipe(j.wid, wx0, wy0, wx1, wy1, 220)
				}
			case .Text:
				if len(j.text) > 0 {
					if !run_cua(j, fmt.tprintf(`{{"op":"key","key":%q}}`, j.text)) && j.wid > 0 {
						_ = diri_os_phone_post_text(j.wid, strings.clone_to_cstring(j.text, context.temp_allocator))
					}
				}
			case .Home:
				if j.dev_kind == .Mirror {
					// iPhone Mirroring shortcut: Cmd+1 = Home
					if j.wid > 0 {
						_ = diri_os_phone_post_shortcut(j.wid, 18, MOD_CMD)
					} else {
						_ = run_cua(j, `{"op":"swipe","x0":0.5,"y0":0.97,"x1":0.5,"y1":0.65,"duration_ms":180}`)
					}
				} else if j.wid > 0 {
					// Simulator.app: Shift+Cmd+H = Home (kVK_ANSI_H = 4)
					_ = diri_os_phone_post_shortcut(j.wid, 4, MOD_CMD | MOD_SHIFT)
				} else {
					_ = run_cua(j, `{"op":"swipe","x0":0.5,"y0":0.97,"x1":0.5,"y1":0.65,"duration_ms":180}`)
				}
			case .Back:
				// Universal iOS left-edge back swipe
				if !run_cua(j, `{"op":"swipe","x0":0.04,"y0":0.50,"x1":0.68,"y1":0.50,"duration_ms":200}`) && j.wid > 0 {
					wx0, wy0 := map_pt(j, 0.04, 0.50)
					wx1, wy1 := map_pt(j, 0.68, 0.50)
					_ = diri_os_phone_post_swipe(j.wid, wx0, wy0, wx1, wy1, 200)
				}
			case .Rotate:
				if j.wid > 0 {
					// Simulator.app: Cmd+Right Arrow (kVK_RightArrow = 124) rotates clockwise
					_ = diri_os_phone_post_shortcut(j.wid, 124, MOD_CMD)
				}
			case .Boot_Sim:
				if len(j.udid) > 0 {
					_, _, _, _ = proc_exec(os.Process_Desc{command = {"xcrun", "simctl", "boot", j.udid}}, context.temp_allocator)
					_, _, _, _ = proc_exec(os.Process_Desc{command = {"open", "-a", "Simulator", "--args", "-CurrentDeviceUDID", j.udid}}, context.temp_allocator)
					phone_discovery_refresh_async(true)
				}
			case .Open_Simulator:
				_, _, _, _ = proc_exec(os.Process_Desc{command = {"open", "-a", "Simulator"}}, context.temp_allocator)
				time.sleep(600 * time.Millisecond)
				phone_discovery_refresh_async(true)
			}
			diri_os_request_render()
		}, self_cleanup = true)
		if th == nil {
			delete(job.surface_id); delete(job.udid); delete(job.owner); delete(job.text)
			delete(job.cua_bin); delete(job.sock_path); free(job)
		}
	}
}

phone_boot_simulator_async :: proc(app: ^App_State, pp: ^Phone_Pane_State, dev: Phone_Pane_Device) {
	if pp != nil {
		d := dev
		d.booted = true
		phone_pane_select_device(pp, d)
	}
	phone_dispatch_action_async(app, pp, .Boot_Sim, 0, 0, 0, 0)
}

// ── Pin-to-Composer Attachment (Mirrors `browser_polish.odin`) ───────────────

phone_slot_index :: proc(app: ^App_State, pp: ^Phone_Pane_State) -> int {
	if app == nil || pp == nil do return -1
	base := uintptr(&app.phones[0])
	p := uintptr(pp)
	if p < base do return -1
	slot := int((p - base) / size_of(Phone_Pane_State))
	if slot < 0 || slot >= MAX_PHONE_SESSIONS do return -1
	return slot
}

phone_agent_index_for_pane :: proc(app: ^App_State, pp: ^Phone_Pane_State) -> int {
	slot := phone_slot_index(app, pp)
	if slot < 0 do return -1
	for i in 0 ..< app.agent_count {
		if ps, ok := row_phone_slot(&app.agents[i]); ok && ps == slot do return i
	}
	return -1
}

// Drops a Pin (coordinate or region) directly into the sibling chat composer as a context chip
// + cropped PNG attachment from the live RGBA frame buffer.
phone_attach_pin_to_composer :: proc(app: ^App_State, pp: ^Phone_Pane_State, pin: Phone_Pin) -> bool {
	if app == nil || pp == nil || !pp.has_device || !pin.active do return false
	pp.pin = pin

	reflex_ready := pp.reflex_status == .Ready || pp.reflex_status == .Driving
	quote_md, who := phone_format_pin_quote(&pp.device, pin, reflex_ready, context.temp_allocator)
	if len(quote_md) == 0 do return false

	// Save a cropped PNG directly from the live RGBA buffer when available.
	img_path := ""
	when HAS_PHONE_PANE {
		sync.mutex_lock(&pp.frame_mu)
		has_px := pp.has_frame && pp.frame_w > 0 && pp.frame_h > 0 && len(pp.rgba_buf) >= int(pp.frame_w) * int(pp.frame_h) * 4
		if has_px {
			cx, cy, cw, ch := phone_pin_crop_rect(pin)
			ts := time.to_unix_nanoseconds(time.now()) / 1_000_000
			p := fmt.tprintf("%s/pasted-images/phone-pin-%d.png", diri_data_dir(context.temp_allocator), ts)
			if diri_os_phone_save_crop_png(
				raw_data(pp.rgba_buf), pp.frame_w, pp.frame_h,
				cx, cy, cw, ch,
				strings.clone_to_cstring(p, context.temp_allocator),
			) {
				img_path = p
				if pp.device.window_id > 0 {
					owner := string(pp.device.owner_buf[:pp.device.owner_len])
					wcx, wcy, wcw, wch := phone_window_crop_rect(owner, pp.device.win_w, pp.device.win_h)
					ax_x := wcx + cx * wcw
					ax_y := wcy + cy * wch
					ax_w := cw * wcw
					ax_h := ch * wch
					crop_px_w := max(i32(1), i32(f32(pp.frame_w) * cw))
					crop_px_h := max(i32(1), i32(f32(pp.frame_h) * ch))
					_ = window_ax_capture_and_save_sidecar(p, pp.device.window_id, pp.device.pid, crop_px_w, crop_px_h, ax_x, ax_y, ax_w, ax_h)
				}
			}
		}
		sync.mutex_unlock(&pp.frame_mu)
	}

	// Focus sibling chat pane if in a split so the context chip lands straight in its composer.
	if p_idx := phone_agent_index_for_pane(app, pp); p_idx >= 0 {
		if si, _ := find_split_for_agent(app, p_idx); si >= 0 {
			sp := &app.splits[si]
			for pi in 0 ..< sp.pane_count {
				ai := sp.panes[pi]
				if ai >= 0 && ai < app.agent_count && row_kind(&app.agents[ai]) == .Chat {
					focus_split_pane(app, si, pi)
					break
				}
			}
		}
	}

	added := composer_quote_add(quote_md, who, true, app = app)
	if len(img_path) > 0 {
		added |= composer_add_attachment(app, img_path)
	}
	if !added do return false
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

// ── Toolbar Geometry & Hit Testing (Matches `browser_tab.odin`) ──────────────

compute_phone_toolbar_geom :: proc(pane_vp: Rect, tier: Size_Tier = .Default, show_reflex: bool = false, reflex_driving: bool = false) -> Phone_Toolbar_Geom {
	g: Phone_Toolbar_Geom
	bar_h: f32 = (tier == .Compact) ? 34.0 : 38.0
	btn_sz: f32 = (tier == .Compact) ? 24.0 : 26.0
	btn_gap: f32 = 2.0
	pad_x: f32 = 8.0
	pill_h: f32 = (tier == .Compact) ? 24.0 : 26.0

	g.bar_r = Rect{pane_vp.x, pane_vp.y, pane_vp.w, min(bar_h, pane_vp.h)}
	btn_y := g.bar_r.y + (g.bar_r.h - btn_sz) * 0.5
	pill_y := g.bar_r.y + (g.bar_r.h - pill_h) * 0.5

	// Right-side controls right-to-left: Rotate, Home, Back, optional quiet Reflex affordance, then Interact|Pin toggle.
	rx := g.bar_r.x + g.bar_r.w - pad_x
	min_dev_w: f32 = 88.0
	left_x := g.bar_r.x + pad_x

	alloc_btn :: proc(rx: ^f32, left_x, min_dev_w, btn_sz, btn_gap, btn_y: f32) -> Rect {
		cand := rx^ - btn_sz
		if cand - 8.0 - left_x < min_dev_w do return {}
		rx^ = cand - btn_gap
		return Rect{cand, btn_y, btn_sz, btn_sz}
	}

	g.rotate_r = alloc_btn(&rx, left_x, min_dev_w, btn_sz, btn_gap, btn_y)
	g.home_r   = alloc_btn(&rx, left_x, min_dev_w, btn_sz, btn_gap, btn_y)
	g.back_r   = alloc_btn(&rx, left_x, min_dev_w, btn_sz, btn_gap, btn_y)

	// Quiet Reflex affordance: only shown when Reflex is actively connected or driving (never an idle fake badge).
	if show_reflex {
		rf_w := reflex_driving ? (measure_text("Reflex", 11.5, .Medium) + 30.0) : btn_sz
		cand := rx - 4.0 - rf_w
		if cand - 8.0 - left_x >= min_dev_w {
			g.reflex_r = Rect{cand, reflex_driving ? pill_y : btn_y, rf_w, reflex_driving ? pill_h : btn_sz}
			rx = cand - 4.0
		}
	}

	// Segmented toggle: Interact | Pin
	int_w := measure_text("Interact", 11.5, .Medium) + 14.0
	pin_w := measure_text("Pin", 11.5, .Medium) + 14.0
	seg_w := int_w + pin_w + 4.0
	seg_x := rx - 6.0 - seg_w
	if seg_x - 8.0 - left_x >= min_dev_w {
		g.seg_r = Rect{seg_x, pill_y, seg_w, pill_h}
		g.interact_r = Rect{seg_x + 2.0, pill_y + 2.0, int_w, pill_h - 4.0}
		g.pin_r = Rect{g.interact_r.x + int_w, pill_y + 2.0, pin_w, pill_h - 4.0}
		rx = seg_x - 8.0
	} else {
		rx -= 6.0
	}

	dev_w := clamp(rx - left_x, 60.0, 220.0)
	g.device_r = Rect{left_x, pill_y, dev_w, pill_h}

	cy := pane_vp.y + g.bar_r.h + 1.0
	g.canvas_r = Rect{
		x = pane_vp.x,
		y = cy,
		w = max(0, pane_vp.w),
		h = max(0, (pane_vp.y + pane_vp.h) - cy),
	}
	return g
}

phone_toolbar_hit_test :: proc(pp: ^Phone_Pane_State, mx, my: f32) -> Phone_Toolbar_Action {
	if pp == nil do return .None
	g := pp.geom
	if rect_contains(g.device_r, mx, my) do return .Open_Device_Menu
	if g.reflex_r.w > 0 && rect_contains(g.reflex_r, mx, my) do return .Reflex_Click
	if g.interact_r.w > 0 && rect_contains(g.interact_r, mx, my) do return .Mode_Interact
	if g.pin_r.w > 0 && rect_contains(g.pin_r, mx, my) do return .Mode_Pin
	if pp.has_device {
		if g.back_r.w > 0 && rect_contains(g.back_r, mx, my) do return .Back
		if g.home_r.w > 0 && rect_contains(g.home_r, mx, my) do return .Home
		if g.rotate_r.w > 0 && rect_contains(g.rotate_r, mx, my) do return .Rotate
	} else if pp.empty_btn_r.w > 0 && rect_contains(pp.empty_btn_r, mx, my) {
		return .Open_Simulator
	}
	return .None
}

phone_pane_cursor :: proc(pp: ^Phone_Pane_State, mx, my: f32) -> Cursor_Kind {
	if pp == nil do return .Arrow
	if phone_toolbar_hit_test(pp, mx, my) != .None do return .Pointer
	if pp.has_device && rect_contains(pp.screen_r, mx, my) do return .Pointer
	return .Arrow
}

// ── Device Picker Dropdown Menu (`ID_PHONE_DEVICE_MENU`) ─────────────────────

Phone_Pane_Device_Menu_State :: struct {
	anchor_r: Rect,
	popup_r:  Rect,
	slot:     int,
	devices:  [MAX_PHONE_DEVICES]Phone_Pane_Device,
	count:    int,
	has_reflex_row: bool,
}

g_phone_dev_menu: Phone_Pane_Device_Menu_State

PHONE_DEV_MENU_W :: f32(256.0)
PHONE_DEV_ROW_H  :: f32(34.0)

phone_device_menu_open :: proc(app: ^App_State, pp: ^Phone_Pane_State, anchor: Rect, win_w, win_h: f32) {
	if app == nil || pp == nil do return
	slot := phone_slot_index(app, pp)
	if slot < 0 do return

	phone_discovery_refresh_async(true)
	devs: [MAX_PHONE_DEVICES]Phone_Pane_Device
	n := phone_discovery_snapshot(devs[:])
	// Include currently attached device if discovery hasn't populated yet (e.g. deterministic fixture).
	if n == 0 && pp.has_device {
		devs[0] = pp.device
		n = 1
	}

	vis_rows := min(n, 8)
	has_reflex := pp.reflex_status != .Unavailable
	h := f32(max(1, vis_rows)) * PHONE_DEV_ROW_H + 12.0
	if has_reflex do h += 34.0
	pr := anchor_popup(anchor, PHONE_DEV_MENU_W, h, win_w, win_h)

	g_phone_dev_menu = Phone_Pane_Device_Menu_State{
		anchor_r       = anchor,
		popup_r        = pr,
		slot           = slot,
		count          = vis_rows,
		has_reflex_row = has_reflex,
	}
	for i in 0 ..< vis_rows do g_phone_dev_menu.devices[i] = devs[i]

	sel := 0
	if pp.has_device {
		cur_sid := phone_device_surface_id(&pp.device)
		for i in 0 ..< vis_rows {
			if phone_device_surface_id(&devs[i]) == cur_sid {
				sel = i
				break
			}
		}
	}

	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id             = ID_PHONE_DEVICE_MENU,
		kind           = .Dropdown,
		bounds         = pr,
		trigger_bounds = anchor,
		roving_count   = i32(max(1, vis_rows)),
		roving_index   = i32(sel),
	}) {
		trigger_overlay_entrance(app)
	}
}

phone_device_menu_row_rect :: proc(pr: Rect, row_i: int) -> Rect {
	return Rect{pr.x + 6.0, pr.y + 6.0 + f32(row_i) * PHONE_DEV_ROW_H, pr.w - 12.0, PHONE_DEV_ROW_H - 2.0}
}

phone_device_menu_reflex_rect :: proc(m: ^Phone_Pane_Device_Menu_State) -> Rect {
	if !m.has_reflex_row do return {}
	y := m.popup_r.y + m.popup_r.h - 32.0
	return Rect{m.popup_r.x + 6.0, y, m.popup_r.w - 12.0, 26.0}
}

phone_device_menu_draw :: proc(dl: ^Draw_List, app: ^App_State, roving: int, sc: f32, th: ^Theme) {
	m := &g_phone_dev_menu
	if m.slot < 0 || m.slot >= MAX_PHONE_SESSIONS || !app.phone_used[m.slot] do return
	pp := &app.phones[m.slot]
	pr := m.popup_r
	spr := rect_scale_center(pr, sc)
	draw_surface(dl, spr, 4, 12.0, th, 2)
	old := clip_push(dl, spr)
	defer dl.clip = old

	if m.count == 0 {
		ir := phone_device_menu_row_rect(pr, 0)
		rov := roving == 0
		if rov {
			if !skin_draw_menu_row(dl, ir, th, true, 8.0) do draw_rect(dl, ir, th.hover_fill, 8.0)
		}
		draw_ui_icon(dl, .Viewport_Mobile, ir.x + 15.0, ir.y + ir.h * 0.5, 13.0, rov ? skin_selection_fg(th, true, th.text) : th.text_muted)
		draw_text_ellipsized(dl, "Open Simulator", ir.x + 32.0, ir, max(20.0, ir.w - 40.0), 12.5, rov ? skin_selection_fg(th, true, th.text) : th.text, .Regular)
	} else {
		cur_sid := pp.has_device ? phone_device_surface_id(&pp.device) : ""
		for i in 0 ..< m.count {
			d := &m.devices[i]
			ir := phone_device_menu_row_rect(pr, i)
			rov := roving == i
			if rov {
				if !skin_draw_menu_row(dl, ir, th, true, 8.0) do draw_rect(dl, ir, th.hover_fill, 8.0)
			}

			selected := len(cur_sid) > 0 && phone_device_surface_id(d) == cur_sid
			ic := rov ? skin_selection_fg(th, true, th.text) : (selected ? th.text : th.text_muted)
			draw_ui_icon(dl, .Viewport_Mobile, ir.x + 15.0, ir.y + ir.h * 0.5, 13.0, ic)

			name := phone_device_name(d)
			meta := ""
			if d.kind == .Mirror {
				meta = "Mirrored"
			} else if d.booted {
				meta = phone_device_runtime(d)
			} else {
				meta = "Boot"
			}

			right_pad: f32 = selected ? 26.0 : 10.0
			meta_w := len(meta) > 0 ? measure_text(meta, 11.0, .Regular) + 10.0 : 0.0
			draw_text_ellipsized(
				dl, name, ir.x + 32.0, ir,
				max(20.0, ir.w - 38.0 - right_pad - meta_w),
				12.5, rov ? skin_selection_fg(th, true, th.text) : (selected ? th.text : th.text_secondary), .Regular,
			)
			if len(meta) > 0 {
				mcol := rov ? skin_selection_sub_fg(th, true, th.text_muted) : ((!d.booted && d.kind == .Simulator) ? th.text_secondary : th.text_muted)
				draw_text_right(dl, meta, ir, right_pad, 11.0, mcol, .Regular)
			}
			if selected {
				draw_ui_icon(dl, .Check, ir.x + ir.w - 13.0, ir.y + ir.h * 0.5, 12.0, rov ? skin_selection_fg(th, true, th.text) : th.text)
			}
		}
	}

	// Quiet Reflex status footer inside the popover (no pulsing badges, no hype).
	if m.has_reflex_row {
		rr := phone_device_menu_reflex_rect(m)
		draw_rect(dl, Rect{pr.x + 12.0, rr.y - 4.0, pr.w - 24.0, 1.0}, th.border)
		status_lbl := "Reflex not installed"
		scol := th.text_muted
		switch pp.reflex_status {
		case .Driving:
			status_lbl = "Reflex driving"
			scol = th.status_active
		case .Ready:
			status_lbl = "Reflex ready"
			scol = th.text_secondary
		case .Not_Installed:
			status_lbl = "Set up Reflex"
			scol = th.text_secondary
		case .Unavailable:
		}
		draw_ui_icon(dl, .Activity, rr.x + 14.0, rr.y + rr.h * 0.5, 11.5, scol)
		draw_text_ellipsized(dl, status_lbl, rr.x + 28.0, rr, max(20.0, rr.w - 36.0), 11.5, scol, .Regular)
	}
}

phone_device_menu_hover :: proc(app: ^App_State, mx, my: f32) {
	m := &g_phone_dev_menu
	rows := max(1, m.count)
	for i in 0 ..< rows {
		if rect_contains(phone_device_menu_row_rect(m.popup_r, i), mx, my) {
			behavior_set_roving_index(&app.beh, ID_PHONE_DEVICE_MENU, i32(i))
			return
		}
	}
}

phone_device_menu_apply_row :: proc(app: ^App_State, row_i: int) {
	m := &g_phone_dev_menu
	if m.slot < 0 || m.slot >= MAX_PHONE_SESSIONS || !app.phone_used[m.slot] do return
	pp := &app.phones[m.slot]
	if m.count == 0 {
		phone_dispatch_action_async(app, pp, .Open_Simulator, 0, 0, 0, 0)
		return
	}
	if row_i < 0 || row_i >= m.count do return
	dev := m.devices[row_i]
	if dev.kind == .Simulator && !dev.booted {
		phone_boot_simulator_async(app, pp, dev)
	} else {
		phone_pane_select_device(pp, dev)
	}
	phone_pane_sync_agent_title(app, m.slot)
}

phone_device_menu_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	m := &g_phone_dev_menu
	rows := max(1, m.count)
	for i in 0 ..< rows {
		if rect_contains(phone_device_menu_row_rect(m.popup_r, i), mx, my) {
			phone_device_menu_apply_row(app, i)
			behavior_dismiss_top(&app.beh)
			return true
		}
	}
	if m.has_reflex_row && rect_contains(phone_device_menu_reflex_rect(m), mx, my) {
		behavior_dismiss_top(&app.beh)
		return true
	}
	return false
}

// ── Event Handling (Interact & Pin Modes) ────────────────────────────────────

phone_pane_apply_toolbar_action :: proc(
	app: ^App_State,
	pp: ^Phone_Pane_State,
	act: Phone_Toolbar_Action,
	win_w, win_h: f32,
) {
	if pp == nil || act == .None do return
	switch act {
	case .None:
	case .Open_Device_Menu:
		phone_device_menu_open(app, pp, pp.geom.device_r, win_w, win_h)
	case .Reflex_Click:
		if pp.reflex_status == .Driving {
			reflex_sidecar_abort_for_thread("")
		} else {
			phone_device_menu_open(app, pp, pp.geom.device_r, win_w, win_h)
		}
	case .Mode_Interact:
		pp.mode = .Interact
		pp.pin_dragging = false
	case .Mode_Pin:
		pp.mode = .Pin
		pp.interact_dragging = false
	case .Back:
		phone_dispatch_action_async(app, pp, .Back, 0, 0, 0, 0)
	case .Home:
		phone_dispatch_action_async(app, pp, .Home, 0, 0, 0, 0)
	case .Rotate:
		pp.landscape = !pp.landscape
		phone_dispatch_action_async(app, pp, .Rotate, 0, 0, 0, 0)
	case .Open_Simulator:
		phone_dispatch_action_async(app, pp, .Open_Simulator, 0, 0, 0, 0)
	}
}

phone_pane_handle_mouse_down :: proc(app: ^App_State, pp: ^Phone_Pane_State, mx, my, win_w, win_h: f32) -> bool {
	if pp == nil do return false
	if act := phone_toolbar_hit_test(pp, mx, my); act != .None {
		phone_pane_apply_toolbar_action(app, pp, act, win_w, win_h)
		return true
	}
	if !pp.has_device do return false
	nx, ny, inside := phone_screen_to_norm(pp.screen_r, mx, my)
	if !inside do return false

	if pp.mode == .Pin {
		pp.pin_dragging = true
		pp.pin_drag_x0, pp.pin_drag_y0 = nx, ny
		pp.pin_drag_x1, pp.pin_drag_y1 = nx, ny
		return true
	}
	// Interact mode: track press so mouse-up distinguishes tap (<6pt) from swipe (>=6pt).
	pp.interact_dragging = true
	pp.drag_start_px, pp.drag_start_py = mx, my
	pp.drag_x0, pp.drag_y0 = nx, ny
	pp.drag_x1, pp.drag_y1 = nx, ny
	return true
}

phone_pane_handle_mouse_move :: proc(pp: ^Phone_Pane_State, mx, my: f32) {
	if pp == nil do return
	if pp.pin_dragging && pp.screen_r.w > 1.0 && pp.screen_r.h > 1.0 {
		pp.pin_drag_x1 = clamp((mx - pp.screen_r.x) / pp.screen_r.w, 0.0, 1.0)
		pp.pin_drag_y1 = clamp((my - pp.screen_r.y) / pp.screen_r.h, 0.0, 1.0)
	} else if pp.interact_dragging && pp.screen_r.w > 1.0 && pp.screen_r.h > 1.0 {
		pp.drag_x1 = clamp((mx - pp.screen_r.x) / pp.screen_r.w, 0.0, 1.0)
		pp.drag_y1 = clamp((my - pp.screen_r.y) / pp.screen_r.h, 0.0, 1.0)
	}
}

phone_pane_handle_mouse_up :: proc(app: ^App_State, pp: ^Phone_Pane_State, mx, my: f32) -> bool {
	if pp == nil do return false
	if pp.pin_dragging {
		pp.pin_dragging = false
		if pp.screen_r.w > 1.0 && pp.screen_r.h > 1.0 {
			pp.pin_drag_x1 = clamp((mx - pp.screen_r.x) / pp.screen_r.w, 0.0, 1.0)
			pp.pin_drag_y1 = clamp((my - pp.screen_r.y) / pp.screen_r.h, 0.0, 1.0)
		}
		dx := abs(pp.pin_drag_x1 - pp.pin_drag_x0)
		dy := abs(pp.pin_drag_y1 - pp.pin_drag_y0)
		is_reg := dx >= 0.035 && dy >= 0.025
		pin := Phone_Pin{
			active     = true,
			is_region  = is_reg,
			nx         = is_reg ? min(pp.pin_drag_x0, pp.pin_drag_x1) : pp.pin_drag_x1,
			ny         = is_reg ? min(pp.pin_drag_y0, pp.pin_drag_y1) : pp.pin_drag_y1,
			nw         = is_reg ? dx : 0,
			nh         = is_reg ? dy : 0,
			dropped_at = app != nil ? app.elapsed_sec : 0,
		}
		_ = phone_attach_pin_to_composer(app, pp, pin)
		return true
	}

	if pp.interact_dragging {
		pp.interact_dragging = false
		dist_px := math.hypot(mx - pp.drag_start_px, my - pp.drag_start_py)
		if dist_px < 6.0 {
			pp.ripple = Phone_Touch_Ripple{
				active     = true,
				nx         = pp.drag_x0,
				ny         = pp.drag_y0,
				at         = app != nil ? app.elapsed_sec : 0,
				from_agent = false,
			}
			phone_dispatch_action_async(app, pp, .Tap, pp.drag_x0, pp.drag_y0, pp.drag_x0, pp.drag_y0)
		} else {
			phone_dispatch_action_async(app, pp, .Swipe, pp.drag_x0, pp.drag_y0, pp.drag_x1, pp.drag_y1)
		}
		return true
	}
	return false
}

phone_pane_handle_scroll :: proc(app: ^App_State, pp: ^Phone_Pane_State, mx, my, dx, dy: f32) -> bool {
	if pp == nil || !pp.has_device || pp.mode != .Interact do return false
	if !rect_contains(pp.screen_r, mx, my) do return false
	if abs(dx) < 1.5 && abs(dy) < 1.5 do return true
	// Throttle wheel bursts to ~6 swipes/sec so trackpad momentum doesn't queue dozens of swipes.
	if app != nil && app.elapsed_sec - pp.last_input_at < 0.16 do return true
	x0, y0, x1, y1 := phone_swipe_from_scroll(dx, dy)
	phone_dispatch_action_async(app, pp, .Swipe, x0, y0, x1, y1)
	return true
}

phone_pane_handle_key :: proc(app: ^App_State, pp: ^Phone_Pane_State, ev: Event) -> bool {
	if pp == nil || !pp.has_device || pp.mode != .Interact do return false
	e := ev
	if e.kind == .Text && e.text_len > 0 {
		txt := string(e.text[:e.text_len])
		phone_dispatch_action_async(app, pp, .Text, 0, 0, 0, 0, txt)
		return true
	}
	if e.kind == .Key_Down && (e.mods & MOD_CMD) == 0 {
		#partial switch e.key {
		case .Enter:
			phone_dispatch_action_async(app, pp, .Text, 0, 0, 0, 0, "\n")
			return true
		case .Backspace:
			if pp.device.window_id > 0 {
				// kVK_Delete = 51
				_ = diri_os_phone_post_shortcut(pp.device.window_id, 51, 0)
				pp.last_input_at = app != nil ? app.elapsed_sec : 0
				pp.last_capture_ms = 0
				return true
			}
		case .Escape:
			if pp.pin.active {
				pp.pin.active = false
				return true
			}
		}
	}
	return false
}

// ── Metal Renderer (Fluid Functionalism, Anti-Slop) ──────────────────────────

@(private = "file")
draw_phone_tb_icon_btn :: proc(
	dl: ^Draw_List,
	r: Rect,
	icon: UI_Icon,
	enabled, hovered: bool,
	th: ^Theme,
	icon_sz: f32 = 13.0,
) {
	if r.w <= 0 || r.h <= 0 do return
	skinned := skin_draw_button(dl, rect_inset(r, 1.5), 5.0, th, .Toolbar_Icon, enabled && hovered, false, -1.0)
	if !skinned && enabled && hovered {
		draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	}
	col := th.text_muted
	if !enabled {
		col[3] *= 0.36
	} else if hovered || skinned {
		col = th.text
	} else {
		col = th.text_secondary
	}
	draw_ui_icon(dl, icon, r.x + r.w * 0.5, r.y + r.h * 0.5, icon_sz, col)
}

@(private = "file")
draw_phone_home_btn :: proc(dl: ^Draw_List, r: Rect, enabled, hovered: bool, th: ^Theme) {
	if r.w <= 0 || r.h <= 0 do return
	skinned := skin_draw_button(dl, rect_inset(r, 1.5), 5.0, th, .Toolbar_Icon, enabled && hovered, false, -1.0)
	if !skinned && enabled && hovered {
		draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	}
	col := th.text_muted
	if !enabled {
		col[3] *= 0.36
	} else if hovered || skinned {
		col = th.text
	} else {
		col = th.text_secondary
	}
	// Clean minimalist Home ring matching Untitled UI 1.5pt stroke weight
	sz: f32 = 11.0
	hr := Rect{math.round(r.x + (r.w - sz) * 0.5), math.round(r.y + (r.h - sz) * 0.5), sz, sz}
	draw_rect(dl, hr, Color{0, 0, 0, 0}, sz * 0.5, col, 1.4)
}

draw_phone_pane :: proc(
	dl: ^Draw_List,
	pane_vp: Rect,
	pp: ^Phone_Pane_State,
	focused: bool,
	th: ^Theme,
	tier: Size_Tier,
	mx, my: f32,
	blocked: bool,
	elapsed_sec: f64,
) -> (want_anim: bool) {
	if pp == nil || pane_vp.w < 40.0 || pane_vp.h < 60.0 do return false
	pp.visible_this_frame = true

	show_reflex := pp.reflex_status == .Driving || pp.reflex_connected
	reflex_driving := pp.reflex_status == .Driving
	g := compute_phone_toolbar_geom(pane_vp, tier, show_reflex, reflex_driving)
	pp.geom = g
	pp.screen_r = {}
	pp.empty_btn_r = {}
	sm := size_metrics(tier)

	old_clip := clip_push(dl, pane_vp)
	defer dl.clip = old_clip

	// ── 1. Top Toolbar (38pt, identical elevation & hairline to Browser) ─────
	if !skin_draw_toolbar_strip(dl, g.bar_r, th) {
		draw_rect(dl, g.bar_r, surface_color(th, 1), 0)
		draw_rect(dl, Rect{g.bar_r.x, g.bar_r.y + g.bar_r.h, g.bar_r.w, 1.0}, th.border)
	}

	// Device picker popup
	dev_hov := !blocked && rect_contains(g.device_r, mx, my)
	dev_skinned := skin_draw_button(dl, g.device_r, 5.0, th, .Select_Cap, dev_hov, false, -1.0)
	if !dev_skinned {
		dev_fill := dev_hov ? th.hover_fill : surface_color(th, 2)
		dev_bdr := dev_hov ? th.border_strong : th.border
		draw_rect(dl, g.device_r, dev_fill, g.device_r.h * 0.5, dev_bdr, 1.0)
	}

	dev_ic := pp.has_device ? (dev_hov ? th.text : th.text_secondary) : th.text_muted
	draw_ui_icon(dl, .Viewport_Mobile, g.device_r.x + 13.0, g.device_r.y + g.device_r.h * 0.5, 12.5, dev_ic)
	tbuf: [96]u8
	dev_lbl := pp.has_device ? phone_pane_display_title(pp, tbuf[:]) : "No phone open"
	draw_text_ellipsized(
		dl, dev_lbl,
		g.device_r.x + 24.0, g.device_r,
		max(18.0, g.device_r.w - 48.0),
		12.0, pp.has_device ? th.text : (dev_skinned ? th.text_secondary : th.text_muted), .Regular,
	)
	draw_ui_icon(dl, .Chevron_Down, g.device_r.x + g.device_r.w - 11.0, g.device_r.y + g.device_r.h * 0.5, 10.5, dev_skinned ? rgba_hex(0x0B1F3A) : th.text_muted)
	tip_hov(dev_hov, g.device_r, "Choose phone")

	// Mode segmented toggle: Interact | Pin
	if g.seg_r.w > 0 {
		int_hov := !blocked && rect_contains(g.interact_r, mx, my)
		pin_hov := !blocked && rect_contains(g.pin_r, mx, my)
		if skin_draw_segmented_bar(dl, g.seg_r, th) {
			_ = skin_draw_segment(dl, g.seg_r, g.interact_r, true, false, pp.mode == .Interact, int_hov, th)
			_ = skin_draw_segment(dl, g.seg_r, g.pin_r, false, true, pp.mode == .Pin, pin_hov, th)
		} else {
			draw_rect(dl, g.seg_r, th.hover_fill, g.seg_r.h * 0.5, th.border, 1.0)
			sel_fill := th.dark ? th.surfaces[3] : th.surfaces[1]
			if pp.mode == .Interact {
				draw_rect(dl, g.interact_r, sel_fill, g.interact_r.h * 0.5, th.border, 0.5)
			} else {
				draw_rect(dl, g.pin_r, sel_fill, g.pin_r.h * 0.5, th.border, 0.5)
			}
		}
		draw_text_center(dl, "Interact", g.interact_r, 11.5, skin_tab_fg(th, pp.mode == .Interact, int_hov, pp.mode == .Interact ? th.text : th.text_secondary), .Medium)
		draw_text_center(dl, "Pin", g.pin_r, 11.5, skin_tab_fg(th, pp.mode == .Pin, pin_hov, pp.mode == .Pin ? th.text : th.text_secondary), .Medium)
		tip_hov(int_hov, g.interact_r, "Tap and swipe directly")
		tip_hov(pin_hov, g.pin_r, "Pin coordinate or region to chat")
	}

	// Quiet Reflex affordance (only rendered when Reflex is connected or actively driving — never an idle fake badge).
	if g.reflex_r.w > 0 {
		rf_hov := !blocked && rect_contains(g.reflex_r, mx, my)
		if reflex_driving {
			ac := th.status_active
			rf_fill := rf_hov ? th.hover_fill : Color{ac[0], ac[1], ac[2], th.dark ? 0.14 : 0.11}
			rf_bdr := Color{ac[0], ac[1], ac[2], 0.45}
			draw_rect(dl, g.reflex_r, rf_fill, g.reflex_r.h * 0.5, rf_bdr, 1.0)
			// Static motivated state dot (never pulses) + concise label
			draw_rect(dl, Rect{g.reflex_r.x + 8.0, g.reflex_r.y + (g.reflex_r.h - 6.0) * 0.5, 6.0, 6.0}, ac, 3.0)
			draw_text_ellipsized(dl, "Reflex", g.reflex_r.x + 18.0, g.reflex_r, max(16.0, g.reflex_r.w - 22.0), 11.5, ac, .Medium)
			tip_hov(rf_hov, g.reflex_r, "Reflex driving · click to stop")
		} else {
			draw_phone_tb_icon_btn(dl, g.reflex_r, .Activity, true, rf_hov, th, 12.5)
			tip_hov(rf_hov, g.reflex_r, "Reflex connected")
		}
	}

	// Device actions: Back, Home, Rotate
	has_dev := pp.has_device
	back_hov := !blocked && has_dev && rect_contains(g.back_r, mx, my)
	home_hov := !blocked && has_dev && rect_contains(g.home_r, mx, my)
	rot_hov  := !blocked && has_dev && rect_contains(g.rotate_r, mx, my)
	draw_phone_tb_icon_btn(dl, g.back_r, .Arrow_Left, has_dev, back_hov, th, 13.0)
	draw_phone_home_btn(dl, g.home_r, has_dev, home_hov, th)
	draw_phone_tb_icon_btn(dl, g.rotate_r, .Rotate_Cw, has_dev, rot_hov, th, 12.5)
	tip_hov(back_hov, g.back_r, "Back")
	tip_hov(home_hov, g.home_r, "Home")
	tip_hov(rot_hov, g.rotate_r, "Rotate")

	// ── 2. Center Stage Canvas ───────────────────────────────────────────────
	draw_rect(dl, g.canvas_r, surface_color(th, 0), 0)

	if !pp.has_device {
		// Restrained anti-slop empty state: icon + plain sentence-case label + one quiet button.
		cx := g.canvas_r.x + g.canvas_r.w * 0.5
		cy := g.canvas_r.y + g.canvas_r.h * 0.5 - 14.0
		draw_ui_icon(dl, .Viewport_Mobile, cx, cy - 22.0, 22.0, th.text_muted)
		draw_text_center(dl, "No phone open", Rect{g.canvas_r.x + 16.0, cy, g.canvas_r.w - 32.0, 22.0}, 13.5, th.text_secondary, .Regular)

		btn_lbl := "Open Simulator"
		bw := measure_text(btn_lbl, 12.5, .Medium) + 28.0
		bh: f32 = 30.0
		br := Rect{math.round(cx - bw * 0.5), math.round(cy + 30.0), math.round(bw), bh}
		pp.empty_btn_r = br
		ehov := !blocked && rect_contains(br, mx, my)
		if skin_draw_button(dl, br, bh * 0.5, th, .Primary, ehov, false, elapsed_sec) {
			etch := skin_primary_btn_etch(th)
			if etch[3] > 0.01 do draw_text_center(dl, btn_lbl, Rect{br.x, br.y + 0.8, br.w, br.h}, 12.5, etch, .Medium)
			draw_text_center(dl, btn_lbl, br, 12.5, skin_primary_btn_fg(th), .Medium)
		} else {
			draw_rect(dl, br, ehov ? th.hover_fill : surface_color(th, 2), bh * 0.5, ehov ? th.border_strong : th.border, 1.0)
			draw_text_center(dl, btn_lbl, br, 12.5, ehov ? th.text : th.text_secondary, .Medium)
		}
		return false
	}

	// Reserve quiet bottom caption room ONLY when an agent is actively driving the phone.
	stage_r := g.canvas_r
	show_agent_caption := pp.cua_rim_alpha > 0.02 && pp.cua_action_len > 0
	if show_agent_caption && stage_r.h > 140.0 {
		stage_r.h -= 24.0
	}

	// Compute exact aspect-ratio screen rect.
	src_w := pp.frame_w > 0 ? f32(pp.frame_w) : f32(pp.device.point_w)
	src_h := pp.frame_h > 0 ? f32(pp.frame_h) : f32(pp.device.point_h)
	sr := phone_compute_viewport_rect(stage_r, src_w, src_h, pp.landscape)
	pp.screen_r = sr
	if sr.w < 16.0 || sr.h < 16.0 do return false

	screen_rad := clamp(min(sr.w, sr.h) * 0.075, 10.0, 26.0)

	// Minimal, clean outer hairline frame (zero skeuomorphic hardware clutter).
	outer := Rect{sr.x - 1.0, sr.y - 1.0, sr.w + 2.0, sr.h + 2.0}
	frame_bdr := th.border_strong
	frame_bw: f32 = 1.0
	if pp.cua_rim_alpha > 0.02 {
		// Motivated dynamic state: crisp emerald-teal edge rim while agent/Reflex holds the lease.
		frame_bdr = mix_rgb(th.border_strong, th.status_active, pp.cua_rim_alpha, 0.92)
		frame_bw = 1.0 + 1.0 * pp.cua_rim_alpha
	}
	draw_rect(dl, outer, th.dark ? Color{0.05, 0.05, 0.06, 1.0} : Color{0.96, 0.96, 0.97, 1.0}, screen_rad + 1.0, frame_bdr, frame_bw)

	// Upload & draw the live phone screen from the single reused Metal atlas region.
	if phone_pane_sync_gpu_texture(pp) {
		draw_image_rect(dl, sr, pp.u0, pp.v0, pp.u1, pp.v1, screen_rad)
	} else {
		// Waiting for first frame decode
		draw_text_center(dl, "Connecting…", sr, sm.cap_pt, th.text_muted, .Regular)
	}

	// ── 3. Overlays: Active Pin, Drag Region, Touch Ripple / Agent Reticle ──
	// Active Pin drag selection rectangle
	if pp.pin_dragging {
		x0 := min(pp.pin_drag_x0, pp.pin_drag_x1)
		y0 := min(pp.pin_drag_y0, pp.pin_drag_y1)
		w := abs(pp.pin_drag_x1 - pp.pin_drag_x0)
		h := abs(pp.pin_drag_y1 - pp.pin_drag_y0)
		if w >= 0.015 && h >= 0.015 {
			rr := Rect{sr.x + x0 * sr.w, sr.y + y0 * sr.h, w * sr.w, h * sr.h}
			accent := th.status_active
			draw_rect(dl, rr, Color{accent[0], accent[1], accent[2], 0.14}, 6.0, accent, 1.5)
		}
	}

	// Placed Pin marker or pinned region highlight
	if pp.pin.active {
		accent := th.status_active
		if pp.pin.is_region && pp.pin.nw >= 0.02 && pp.pin.nh >= 0.02 {
			rr := Rect{sr.x + pp.pin.nx * sr.w, sr.y + pp.pin.ny * sr.h, pp.pin.nw * sr.w, pp.pin.nh * sr.h}
			draw_rect(dl, rr, Color{accent[0], accent[1], accent[2], 0.12}, 6.0, accent, 1.5)
		} else {
			px := sr.x + pp.pin.nx * sr.w
			py := sr.y + pp.pin.ny * sr.h
			// Crisp concentric pin dot (readable on any wallpaper or app UI)
			draw_rect(dl, Rect{px - 8.0, py - 8.0, 16.0, 16.0}, accent, 8.0, Color{1, 1, 1, 0.96}, 2.0)
		}
	}

	// Brief motivated touch ripple (user tap) or agent tap reticle (CUA/Reflex driving)
	if pp.ripple.active {
		age := f32(clamp((elapsed_sec - pp.ripple.at) / 0.45, 0.0, 1.0))
		alpha := (1.0 - age) * (pp.ripple.from_agent ? 0.90 : 0.72)
		px := sr.x + pp.ripple.nx * sr.w
		py := sr.y + pp.ripple.ny * sr.h
		rad := 8.0 + age * (pp.ripple.from_agent ? 16.0 : 12.0)
		col := pp.ripple.from_agent ? th.status_active : th.text
		draw_rect(
			dl,
			Rect{px - rad, py - rad, rad * 2.0, rad * 2.0},
			Color{col[0], col[1], col[2], alpha * 0.16},
			rad,
			Color{col[0], col[1], col[2], alpha},
			1.5,
		)
		if pp.ripple.from_agent {
			// Center target dot for motivated agent action reticle
			draw_rect(dl, Rect{px - 3.5, py - 3.5, 7.0, 7.0}, Color{col[0], col[1], col[2], alpha}, 3.5)
		}
		want_anim = true
	} else if pp.cua_rim_alpha > 0.05 && pp.has_cua_tap {
		// Steady subtle target reticle while an agent action is in flight
		px := sr.x + pp.cua_tap_nx * sr.w
		py := sr.y + pp.cua_tap_ny * sr.h
		col := th.status_active
		a := pp.cua_rim_alpha
		draw_rect(
			dl,
			Rect{px - 13.0, py - 13.0, 26.0, 26.0},
			Color{col[0], col[1], col[2], 0.14 * a},
			13.0,
			Color{col[0], col[1], col[2], 0.92 * a},
			1.5,
		)
		draw_rect(dl, Rect{px - 3.5, py - 3.5, 7.0, 7.0}, Color{col[0], col[1], col[2], 0.95 * a}, 3.5)
	}

	// Quiet bottom caption ONLY while agent/Reflex is actively driving this phone.
	if show_agent_caption {
		cap_r := Rect{g.canvas_r.x + 16.0, g.canvas_r.y + g.canvas_r.h - 24.0, g.canvas_r.w - 32.0, 18.0}
		col := th.text_secondary
		col[3] *= pp.cua_rim_alpha
		draw_text_center(dl, phone_pane_cua_action(pp), cap_r, sm.micro_pt, col, .Regular)
	}

	_ = focused
	return want_anim
}
