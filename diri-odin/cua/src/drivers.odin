package cua

import "core:c"
import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED SURFACE REGISTRY & PLATFORM HAL FFI BINDINGS
//
// Routes any surface ID transparently to its fastest native backend:
//   - `tab:b<id>`   -> User's browser extension bridge (background tabs, 0 focus steal)
//   - `tab:<id>`    -> Pure Odin CDP (headless Chromium, 0 focus steal)
//   - `win:<wid>`   -> Batched macOS AX + SkyLight + ScreenCaptureKit + Vision ANE OCR
//   - `mirror:<wid>`-> macOS iPhone Mirroring (SCK + Vision ANE + SkyLight physical keys)
//   - `sim:<udid>`  -> Headless iOS Simulator (CoreSimulator / simctl + Vision ANE)
//   - `mock:<id>`   -> Deterministic in-memory surface (tests + 10-agent bench)
// ═════════════════════════════════════════════════════════════════════════════

when ODIN_OS == .Darwin {
	foreign import cua_shims "../build/cua_shims.a"
	@(require) foreign import metal_framework "system:Metal.framework" // the edge light (macos_cua_rim.m)
	@(require) foreign import coreaudio_framework "system:CoreAudio.framework" // per-app audio mute (macos_cua_shim.m)
} else when ODIN_OS == .Linux {
	foreign import cua_shims "system:c"
} else when ODIN_OS == .Windows {
	foreign import cua_shims "../build/cua_shims.lib"
} else {
	foreign import cua_shims "../build/cua_shims.a"
}

CUA_ACT_FAILED         :: i32(0)
CUA_ACT_OK_VERIFIED    :: i32(1)
CUA_ACT_OK_UNVERIFIED  :: i32(2)
CUA_ACT_STALE_REF      :: i32(3)
CUA_ACT_POLICY_REFUSED      :: i32(4)
CUA_ACT_UNCERTAIN           :: i32(5)
CUA_ACT_WEB_EDITOR_PRESERVE :: i32(6)

CUA_GUARD_OK                :: i32(0)
CUA_GUARD_GONE              :: i32(1)
CUA_GUARD_ROLE_CHANGED      :: i32(2)
CUA_GUARD_RELABELLED        :: i32(3)
CUA_GUARD_MOVED             :: i32(4)
CUA_GUARD_RESIZED           :: i32(5)
CUA_GUARD_HIT_TEST_MISMATCH :: i32(6)
CUA_GUARD_WINDOW_MISMATCH   :: i32(7)
CUA_GUARD_PIXEL_CHANGED     :: i32(8)
CUA_GUARD_UNSUPPORTED       :: i32(9)

Cua_Ax_Verify_Result :: struct {
	status:         i32,
	live_role:      u8,
	live_enabled:   bool,
	live_x:         f32,
	live_y:         f32,
	live_w:         f32,
	live_h:         f32,
	pos_delta:      f32,
	size_delta:     f32,
	live_window_id: u32,
	live_label:     [160]u8,
	detail:         [160]u8,
}

Cua_Micro_Crop :: struct {
	valid:       bool,
	dhash:       u64,
	luma:        [256]u8,
	norm_x:      f32,
	norm_y:      f32,
	crop_w_norm: f32,
	crop_h_norm: f32,
}

Cua_Permissions :: struct {
	accessibility:    bool,
	screen_recording: bool,
	skylight:         bool,
}

Cua_Window_Info :: struct {
	window_id:        u32,
	pid:              i32,
	x, y, w, h:       f32,
	layer:            i32,
	is_onscreen:      bool,
	is_iphone_mirror: bool,
	is_off_space:     bool,
	is_chromium:      bool,
	app_name:         [128]u8,
	title:            [256]u8,
	bundle_id:        [128]u8,
}

Cua_Raw_Node :: struct {
	native_id:     u64,
	parent_idx:    u16,
	flags:         u16,
	role:          u8,
	_pad:          u8,
	x, y, w, h:    f32,
	label:         [160]u8,
	value:         [160]u8,
	automation_id: [64]u8,
	url:           [128]u8,
}

Cua_Sim_Info :: struct {
	udid:    [64]u8,
	name:    [128]u8,
	runtime: [64]u8,
	booted:  bool,
}

Cua_Cursor_Overlay_Event :: struct {
	agent_slot:     u32,
	kind:           u8,
	window_id:      u32,
	win_x:          f32,
	win_y:          f32,
	win_w:          f32,
	win_h:          f32,
	norm_x:         f32,
	norm_y:         f32,
	target_x:       f32,
	target_y:       f32,
	target_w:       f32,
	target_h:       f32,
	rgba:           u32,
	agent_label:    [32]u8,
	action_callout: [48]u8,
}

Cua_Som_Box :: struct {
	x, y, w, h: f32,
	ref:        u16,
}

CUA_TRACK_ATTACHED  :: i32(0)
CUA_TRACK_DRAGGING  :: i32(1)
CUA_TRACK_OFFSCREEN :: i32(2)
CUA_TRACK_CLOSED    :: i32(3)

CUA_TRACK_FADE_NONE :: i32(0)
CUA_TRACK_FADE_OUT  :: i32(1)
CUA_TRACK_FADE_IN   :: i32(2)

Cua_Track_Rect :: struct {
	x, y, w, h: f64,
}

Cua_Track_State :: struct {
	mode:                  i32,
	last_frame:            Cua_Track_Rect,
	has_frame:             bool,
	saw_mouse_during_drag: bool,
	consecutive_moves:     i32,
	last_move_sec:         f64,
	drag_enter_sec:        f64,
	last_z_check_sec:      f64,
}

Cua_Track_Action :: struct {
	mode:         i32,
	fade:         i32,
	fade_dur_sec: f64,
	snap_frame:   bool,
	reassert_z:   bool,
	show_panel:   bool,
	hide_panel:   bool,
	close_lane:   bool,
	suspend_rim:  bool,
	high_rate:    bool,
}

Cua_Open_Result :: struct {
	ok:       bool,
	pid:      i32,
	app_name: [128]u8,
	error:    [160]u8,
}

Cua_Mru_Window :: struct {
	window_id: u32,
	pid:       i32,
	app_name:  [128]u8,
	title:     [256]u8,
	bundle_id: [128]u8,
}

Cua_Active_Context :: struct {
	ok:                  bool,
	frontmost_pid:       i32,
	frontmost_window_id: u32,
	frontmost_app:       [128]u8,
	frontmost_bundle_id: [128]u8,
	frontmost_title:     [256]u8,
	focused_role:        [64]u8,
	focused_label:       [160]u8,
	selected_text:       [2048]u8,
	caret_location:      i32,
	caret_length:        i32,
	mru_count:           i32,
	mru_windows:         [3]Cua_Mru_Window,
}

Cua_Llama_Result :: struct {
	ok:         bool,
	available:  bool,
	confidence: f32,
	latency_ms: f32,
	output:     [128]u8,
	error:      [160]u8,
}

Cua_Virtual_Display_Info :: struct {
	display_id: u32,
	width:      i32,
	height:     i32,
	origin_x:   f32,
	origin_y:   f32,
	hi_dpi:     bool,
	name:       [128]u8,
}

@(default_calling_convention = "c")
foreign cua_shims {
	cua_hal_check_permissions      :: proc() -> Cua_Permissions ---
	cua_hal_process_rss_bytes      :: proc() -> u64 ---
	cua_hal_skylight_available     :: proc() -> bool ---
	cua_hal_hid_typing_idle_sec    :: proc() -> f64 ---
	cua_hal_wait_hid_typing_quiet  :: proc(quiet_ms, max_wait_ms: i32) -> bool ---
	cua_hal_is_security_prompt_pid :: proc(pid: i32) -> bool ---
	cua_hal_is_screen_locked       :: proc() -> bool ---
	cua_hal_locked_on_screen_siblings :: proc(pid: i32, target_window_id: u32, out_target_onscreen: ^bool) -> i32 ---
	cua_hal_focus_watch_begin      :: proc(prior_pid, target_pid: i32) -> u64 ---
	cua_hal_focus_watch_target     :: proc(watch_id: u64, target_pid, keep_ms: i32) ---
	cua_hal_focus_watch_end        :: proc(watch_id: u64, tail_ms: i32, out_taken, out_restored: ^bool) ---
	cua_hal_focus_watch_settle     :: proc(max_ms: i32) ---
	cua_focus_switch_is_person     :: proc(since_begin, mouse_idle: f64, click_pid, prior_pid: i32, modifier_idle: f64, launch_key_down: bool) -> bool ---

	cua_hal_list_windows           :: proc(out: ^Cua_Window_Info, cap: i32) -> i32 ---
	cua_hal_get_window_info        :: proc(window_id: u32, out: ^Cua_Window_Info) -> bool ---
	cua_hal_read_ax_tree           :: proc(pid: i32, window_id: u32, out: ^Cua_Raw_Node, cap: i32, max_depth: i32, timeout_ms: i32) -> i32 ---
	cua_hal_read_ax_tree_ex        :: proc(pid: i32, window_id: u32, out: ^Cua_Raw_Node, cap: i32, max_depth: i32, timeout_ms: i32, query: cstring) -> i32 ---
	cua_hal_ax_press               :: proc(pid: i32, native_id: u64) -> bool ---
	cua_hal_ax_set_value           :: proc(pid: i32, native_id: u64, value: cstring) -> bool ---
	cua_hal_ax_click               :: proc(pid: i32, window_id: u32, native_id: u64, is_right, is_double: bool, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_ax_set_value_verified  :: proc(pid: i32, window_id: u32, native_id: u64, value: cstring, clear_only: bool, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_ax_select              :: proc(pid: i32, window_id: u32, native_id: u64, option: cstring, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_ax_insert_text         :: proc(pid: i32, window_id: u32, native_id: u64, text: cstring, mode: i32, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_ax_select_text         :: proc(pid: i32, window_id: u32, native_id: u64, needle: cstring, replacement: cstring, nth: i32, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_ax_scroll              :: proc(pid: i32, window_id: u32, native_id: u64, norm_x, norm_y, dx, dy: f32, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_ax_scroll_to           :: proc(pid: i32, native_id: u64) -> i32 ---
	cua_hal_ax_hover               :: proc(pid: i32, window_id: u32, native_id: u64, norm_x, norm_y: f32) -> i32 ---
	cua_hal_ax_read_value          :: proc(pid: i32, native_id: u64, buf: [^]u8, cap: i32) -> i32 ---
	cua_hal_ax_verify_target       :: proc(pid: i32, window_id: u32, native_id: u64, expected_role: u8, expected_label: cstring, exp_x, exp_y, exp_w, exp_h, move_thresh, resize_thresh: f32, check_hit_test: bool, out: ^Cua_Ax_Verify_Result) -> i32 ---
	cua_hal_ax_invoke_menu         :: proc(pid: i32, menu_path: cstring, err_out: [^]u8, err_cap: i32) -> i32 ---
	cua_hal_ax_invoke_shortcut     :: proc(pid: i32, window_id: u32, key_char: cstring, mods: u32, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_close_window_or_app    :: proc(pid: i32, window_id: u32, close_app: bool, err_out: [^]u8, err_cap: i32) -> bool ---

	cua_hal_capture_window_ocr        :: proc(window_id: u32, max_w, max_h: i32, out: ^Cua_Raw_Node, cap: i32) -> i32 ---
	cua_hal_capture_window_ocr_region :: proc(window_id: u32, max_w, max_h: i32, crop_x, crop_y, crop_w, crop_h: f32, out: ^Cua_Raw_Node, cap: i32) -> i32 ---
	cua_hal_capture_window_ocr_region_fast :: proc(window_id: u32, max_w, max_h: i32, crop_x, crop_y, crop_w, crop_h: f32, out: ^Cua_Raw_Node, cap: i32) -> i32 ---
	cua_hal_warm_ocr_async            :: proc() ---
	cua_hal_window_frame_hash         :: proc(window_id: u32, crop_x, crop_y, crop_w, crop_h: f32) -> u64 ---
	cua_hal_damage_warm               :: proc(window_id: u32) -> bool ---
	cua_hal_damage_arm                :: proc(window_id: u32) -> u64 ---
	cua_hal_damage_wait               :: proc(window_id: u32, token: u64, timeout_ms: i32) -> i32 ---
	cua_hal_damage_stats              :: proc(window_id: u32, out: ^Cua_Damage_Stats) -> bool ---
	cua_hal_damage_shutdown           :: proc() ---
	cua_hal_damage_set_idle_timeout_ms :: proc(idle_ms: i32) ---
	cua_hal_capture_micro_crop        :: proc(window_id: u32, norm_x, norm_y: f32, crop_px: i32, out: ^Cua_Micro_Crop) -> bool ---
	cua_hal_capture_micro_crops_batch :: proc(window_id: u32, norm_xs: [^]f32, norm_ys: [^]f32, count: i32, crop_px: i32, out: [^]Cua_Micro_Crop) -> i32 ---
	cua_hal_capture_window_jpeg    :: proc(window_id: u32, max_dim, quality: i32, som_boxes: [^]Cua_Som_Box, som_count: i32, out_bytes: ^[^]u8, out_w, out_h: ^i32) -> i32 ---
	cua_hal_capture_window_jpeg_region :: proc(window_id: u32, max_dim, quality: i32, crop_x, crop_y, crop_w, crop_h: f32, trim_canvas: bool, som_boxes: [^]Cua_Som_Box, som_count: i32, out_bytes: ^[^]u8, out_w, out_h: ^i32) -> i32 ---
	cua_hal_capture_window_filmstrip_jpeg :: proc(window_id: u32, max_width, quality: i32, crop_x, crop_y, crop_w, crop_h: f32, trim_canvas: bool, frame_count, interval_ms: i32, out_bytes: ^[^]u8, out_w, out_h: ^i32) -> i32 ---
	cua_hal_get_mirror_phone_rect  :: proc(window_id: u32, out_x, out_y, out_w, out_h: ^f32) -> bool ---
	cua_hal_free_bytes             :: proc(ptr: [^]u8) ---
	cua_hal_clipboard_read         :: proc(out_text: ^[^]u8, out_html: ^[^]u8, out_html_len: ^i32) -> i32 ---
	cua_hal_clipboard_write        :: proc(utf8_text: cstring) -> bool ---
	cua_hal_paste_files            :: proc(pid: i32, window_id: u32, paths: [^]cstring, count: i32, physical_keycode_only: bool) -> bool ---
	cua_hal_paste_text             :: proc(pid: i32, window_id: u32, utf8_text: cstring, physical_keycode_only: bool) -> bool ---
	cua_hal_extract_pdf_text       :: proc(path_or_url: cstring, out_text: ^[^]u8, max_chars: i32) -> i32 ---

	cua_hal_prime_window           :: proc(pid: i32, window_id: u32, make_key: bool) -> bool ---
	cua_hal_post_mouse             :: proc(pid: i32, window_id: u32, norm_x, norm_y: f32, is_right, is_double: bool) -> bool ---
	cua_hal_post_mouse_ex          :: proc(pid: i32, window_id: u32, norm_x, norm_y: f32, is_right, is_double, is_chromium: bool, method_out: [^]u8, method_cap: i32) -> bool ---
	cua_hal_post_scroll            :: proc(pid: i32, window_id: u32, norm_x, norm_y, dx, dy: f32) -> bool ---
	cua_hal_post_key               :: proc(pid: i32, keycode: u16, mods: u32) -> bool ---
	cua_hal_post_key_named         :: proc(pid: i32, window_id: u32, key_name: cstring, mods: u32, physical_keycode_only: bool, method_out: [^]u8, method_cap: i32) -> bool ---
	cua_hal_post_text              :: proc(pid: i32, utf8_text: cstring) -> bool ---
	cua_hal_post_text_ex           :: proc(pid: i32, window_id: u32, utf8_text: cstring, physical_keycode_only: bool, method_out: [^]u8, method_cap: i32) -> bool ---
	cua_hal_post_key_locked_only   :: proc(pid: i32, window_id: u32, key_name: cstring, mods: u32, physical_keycode_only: bool, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_post_text_locked_only  :: proc(pid: i32, window_id: u32, utf8_text: cstring, physical_keycode_only: bool, method_out: [^]u8, method_cap: i32) -> i32 ---
	cua_hal_post_swipe             :: proc(pid: i32, window_id: u32, x0, y0, x1, y1: f32, duration_ms: u16) -> bool ---
	cua_hal_post_swipe_ex          :: proc(pid: i32, window_id: u32, x0, y0, x1, y1: f32, duration_ms: u16, inertia: bool) -> bool ---
	cua_hal_post_drag              :: proc(pid: i32, window_id: u32, x0, y0, x1, y1: f32, duration_ms: u16) -> bool ---
	cua_hal_post_drag_ex           :: proc(pid: i32, window_id: u32, x0, y0, x1, y1: f32, duration_ms: u16, mods: u32) -> bool ---
	cua_hal_post_trackpad_gesture     :: proc(wid: u32, pid: c.int, kind: c.int, x, y, value, dx, dy: f64, steps, duration_ms: c.int) -> c.int ---
	cua_hal_validate_trackpad_gesture :: proc(kind: c.int) -> c.int ---
	cua_hal_set_motor              :: proc(mode: i32) ---
	cua_hal_get_motor              :: proc() -> i32 ---

	cua_hal_cursor_overlay             :: proc(ev: ^Cua_Cursor_Overlay_Event) ---
	cua_hal_overlay_confirm_pill       :: proc(agent_slot: u32, window_id: u32, norm_x, norm_y, target_x, target_y, target_w, target_h: f32, rgba: u32, action_label: cstring, timeout_ms: i32) -> i32 ---
	cua_hal_overlay_render_confirm_png :: proc(path: cstring, dark: bool) -> bool ---
	cua_hal_gui_session_available  :: proc() -> bool ---
	cua_hal_default_browser_path   :: proc(out: [^]u8, cap: i32) -> i32 ---
	cua_hal_overlay_run_main_loop  :: proc() ---
	cua_hal_overlay_quit_main_loop :: proc() ---
	cua_hal_overlay_loop_running   :: proc() -> bool ---
	cua_hal_overlay_window_count   :: proc() -> i32 ---
	cua_hal_overlay_describe_lane  :: proc(slot: u32, out: [^]u8, cap: i32) -> i32 ---
	cua_hal_overlay_track_init     :: proc(st: ^Cua_Track_State, x, y, w, h: f64, onscreen: bool, now_sec: f64) ---
	cua_hal_overlay_track_step     :: proc(st: ^Cua_Track_State, now_sec: f64, exists, onscreen: bool, x, y, w, h: f64, mouse_down, reduce_motion: bool) -> Cua_Track_Action ---
	cua_hal_overlay_selftest_track :: proc(out: [^]u8, cap: i32) -> i32 ---
	cua_hal_overlay_render_png     :: proc(path: cstring, dark: bool, lanes: i32, rgba: [^]u32, labels: [^]cstring) -> bool ---
	cua_hal_rim_render_png         :: proc(path: cstring, scene: i32, dark: bool, rim: bool, motion, alive, reveal, cursor_alpha: f32) -> bool ---
	cua_hal_rim_gpu_ms             :: proc(w_px, h_px, frames: i32) -> f64 ---
	cua_hal_rim_gpu_alive          :: proc() -> bool ---
	cua_hal_frontmost_pid          :: proc() -> i32 ---
	cua_hal_read_active_context    :: proc(out: ^Cua_Active_Context) -> bool ---
	cua_hal_activate_pid           :: proc(pid: i32) -> bool ---
	cua_hal_open                   :: proc(target: cstring, app: cstring, activate: bool) -> Cua_Open_Result ---
	cua_hal_app_is_active          :: proc(pid: i32) -> bool ---
	cua_hal_app_name               :: proc(pid: i32, out: [^]u8, cap: i32) -> i32 ---
	cua_hal_parent_pid             :: proc(pid: i32) -> i32 ---
	cua_hal_app_bundle_info        :: proc(pid: i32, bundle_id: [^]u8, bid_cap: i32, name: [^]u8, name_cap: i32, version: [^]u8, ver_cap: i32) -> bool ---
	cua_hal_resolve_installed_app  :: proc(query: cstring, bundle_id: [^]u8, bid_cap: i32, name: [^]u8, name_cap: i32, version: [^]u8, ver_cap: i32) -> bool ---
	cua_hal_set_pid_audio_muted    :: proc(pid: i32, muted: bool, err_buf: [^]u8, err_cap: i32) -> bool ---
	cua_hal_is_pid_audio_muted     :: proc(pid: i32) -> bool ---

	cua_hal_virtual_display_available  :: proc() -> bool ---
	cua_hal_virtual_display_create     :: proc(width, height: i32, name: cstring, out_info: ^Cua_Virtual_Display_Info, err_buf: [^]u8, err_cap: i32) -> bool ---
	cua_hal_virtual_display_list       :: proc(out: ^Cua_Virtual_Display_Info, cap: i32) -> i32 ---
	cua_hal_virtual_display_remove     :: proc(display_id: u32, err_buf: [^]u8, err_cap: i32) -> bool ---
	cua_hal_virtual_display_remove_all :: proc() ---
	cua_hal_move_window_to_display     :: proc(pid: i32, window_id, display_id: u32, err_buf: [^]u8, err_cap: i32) -> bool ---

	cua_rec_open                   :: proc(mp4_path: cstring, width, height, fps: i32) -> rawptr ---
	cua_rec_append_jpeg            :: proc(handle: rawptr, jpeg_bytes: [^]u8, jpeg_len: i32, pts_ms: i64, cursor_x, cursor_y: f32, click_ring: bool, poster_path: cstring) -> bool ---
	cua_rec_grab_window            :: proc(handle: rawptr, window_id: u32) -> rawptr ---
	cua_rec_free_grab              :: proc(grab: rawptr) ---
	cua_rec_grab_changed           :: proc(handle, grab: rawptr, cursor_x, cursor_y: f32, click_ring: bool) -> bool ---
	cua_rec_append_grab            :: proc(handle, grab: rawptr, pts_ms: i64, cursor_x, cursor_y: f32, click_ring: bool, poster_path: cstring) -> bool ---
	cua_rec_append_solid_frame     :: proc(handle: rawptr, rgba: u32, pts_ms: i64, poster_path: cstring) -> bool ---
	cua_rec_close                  :: proc(handle: rawptr, end_pts_ms: i64) -> bool ---

	cua_sim_list                   :: proc(out: ^Cua_Sim_Info, cap: i32) -> i32 ---
	cua_sim_any_booted             :: proc() -> bool ---
	cua_sim_boot_headless          :: proc(udid: cstring) -> bool ---
	cua_sim_observe_ocr            :: proc(udid: cstring, out: ^Cua_Raw_Node, cap: i32) -> i32 ---
	cua_sim_capture_jpeg           :: proc(udid: cstring, max_dim, quality: i32, out_bytes: ^[^]u8, out_w, out_h: ^i32) -> i32 ---
	cua_sim_tap                    :: proc(udid: cstring, norm_x, norm_y: f32) -> bool ---
	cua_sim_swipe                  :: proc(udid: cstring, x0, y0, x1, y1: f32, duration_ms: u16) -> bool ---
	cua_sim_type_text              :: proc(udid: cstring, utf8_text: cstring) -> bool ---
	cua_sim_open_url               :: proc(udid: cstring, url: cstring) -> bool ---

	cua_llama_is_available         :: proc() -> bool ---
	cua_llama_load_model           :: proc(gguf_path: cstring, n_ctx: i32, n_gpu_layers: i32) -> bool ---
	cua_llama_unload_model         :: proc() ---
	cua_llama_is_loaded            :: proc() -> bool ---
	cua_llama_infer_constrained    :: proc(prompt: cstring, gbnf_grammar: cstring, max_tokens: i32) -> Cua_Llama_Result ---
}

when ODIN_OS == .Darwin {
	@(default_calling_convention = "c")
	foreign cua_shims {
		cua_hal_motor_selftest :: proc(err_out: [^]u8, err_cap: i32) -> bool ---
	}
}

when ODIN_OS == .Windows {
	@(default_calling_convention = "c")
	foreign cua_shims {
		cua_win_reg_set_nmh :: proc(subkey_utf8: cstring, manifest_path_utf8: cstring) -> bool ---
	}
}

cstr_buf_to_string :: proc(buf: []u8) -> string {
	for i := 0; i < len(buf); i += 1 {
		if buf[i] == 0 do return string(buf[:i])
	}
	return string(buf)
}

// Test hook so unit tests can inject clipboard text/HTML without touching the real macOS pasteboard.
g_cua_test_clipboard_set:  bool
g_cua_test_clipboard_text: string
g_cua_test_clipboard_html: string

cua_clipboard_read :: proc(allocator := context.temp_allocator) -> (text: string, html: string) {
	if g_cua_test_clipboard_set {
		return strings.clone(g_cua_test_clipboard_text, allocator), strings.clone(g_cua_test_clipboard_html, allocator)
	}
	tptr, hptr: [^]u8
	hlen: i32
	tlen := cua_hal_clipboard_read(&tptr, &hptr, &hlen)
	if tptr != nil {
		if tlen > 0 do text = strings.clone(string(tptr[:tlen]), allocator)
		cua_hal_free_bytes(tptr)
	}
	if hptr != nil {
		if hlen > 0 do html = strings.clone(string(hptr[:hlen]), allocator)
		cua_hal_free_bytes(hptr)
	}
	return text, html
}

cua_clipboard_write :: proc(text: string) -> bool {
	if g_cua_test_clipboard_set {
		g_cua_test_clipboard_text = text
		g_cua_test_clipboard_html = ""
		return true
	}
	return cua_hal_clipboard_write(strings.clone_to_cstring(text, context.temp_allocator))
}

// Test hook so PDF extraction tests don't require external PDFs.
g_cua_test_pdf_set:  bool
g_cua_test_pdf_text: string

cua_extract_pdf_text :: proc(path_or_url: string, max_chars := 32000, allocator := context.temp_allocator) -> string {
	if g_cua_test_pdf_set do return strings.clone(g_cua_test_pdf_text, allocator)
	if len(path_or_url) == 0 do return ""
	ptr: [^]u8
	n := cua_hal_extract_pdf_text(strings.clone_to_cstring(path_or_url, context.temp_allocator), &ptr, i32(max_chars))
	if ptr == nil do return ""
	defer cua_hal_free_bytes(ptr)
	if n <= 0 do return ""
	return strings.clone(string(ptr[:n]), allocator)
}

raw_nodes_to_ui :: proc(raw: []Cua_Raw_Node, allocator := context.temp_allocator) -> []Ui_Node {
	out := make([]Ui_Node, len(raw), allocator)
	for i := 0; i < len(raw); i += 1 {
		r := &raw[i]
		aid := cstr_buf_to_string(r.automation_id[:])
		url := cstr_buf_to_string(r.url[:])
		out[i] = Ui_Node{
			parent        = r.parent_idx,
			role          = Node_Role(min(int(r.role), int(Node_Role.Dialog))),
			flags         = transmute(Node_Flags)r.flags,
			bounds        = Rect{r.x, r.y, r.w, r.h},
			label         = strings.clone(cstr_buf_to_string(r.label[:]), allocator),
			value         = strings.clone(cstr_buf_to_string(r.value[:]), allocator),
			automation_id = len(aid) > 0 ? strings.clone(aid, allocator) : "",
			url           = len(url) > 0 ? strings.clone(url, allocator) : "",
			native_id     = r.native_id,
		}
	}
	return out
}

// ── Deterministic In-Memory Mock Surface (for Tests & 10-Agent Benchmarks) ───

Mock_Surface_State :: struct {
	info:       Surface_Info,
	nodes:      [dynamic]Ui_Node,
	scroll_y:   f32,
	action_cnt: int,
}

Surface_Registry :: struct {
	cdp_port:             int,
	mocks:                [dynamic]Mock_Surface_State,
	mock_only:            bool,
	agent_opened_windows: map[u32]bool,
	agent_opened_tabs:    map[string]bool,
}

registry_init :: proc(reg: ^Surface_Registry, mock_only := false) {
	reg^ = {}
	reg.cdp_port = cdp_resolve_port()
	reg.mock_only = mock_only
	reg.mocks = make([dynamic]Mock_Surface_State, 0, 16)
	reg.agent_opened_windows = make(map[u32]bool, 16)
	reg.agent_opened_tabs = make(map[string]bool, 16)
}

registry_destroy :: proc(reg: ^Surface_Registry) {
	if reg == nil do return
	for &m in reg.mocks {
		delete(m.info.id)
		delete(m.info.title)
		delete(m.info.app_or_url)
		delete(m.info.bundle_id)
		for n in m.nodes {
			delete(n.label)
			delete(n.value)
			delete(n.automation_id)
			delete(n.url)
		}
		delete(m.nodes)
	}
	delete(reg.mocks)
	delete(reg.agent_opened_windows)
	for k in reg.agent_opened_tabs do delete(k)
	delete(reg.agent_opened_tabs)
	reg^ = {}
}

registry_mark_owned_tab :: proc(reg: ^Surface_Registry, surface_id: string) {
	if reg == nil || len(surface_id) == 0 do return
	if surface_id in reg.agent_opened_tabs do return
	reg.agent_opened_tabs[strings.clone(surface_id)] = true
}

registry_unmark_owned_tab :: proc(reg: ^Surface_Registry, surface_id: string) {
	if reg == nil || len(surface_id) == 0 do return
	if surface_id in reg.agent_opened_tabs {
		k, _ := delete_key(&reg.agent_opened_tabs, surface_id)
		delete(k)
	}
}

registry_is_owned_surface :: proc(reg: ^Surface_Registry, info: Surface_Info) -> bool {
	if reg == nil do return false
	#partial switch info.kind {
	case .Desktop_Window:
		return info.window_id != 0 && (info.window_id in reg.agent_opened_windows)
	case .Browser_Tab:
		return info.id in reg.agent_opened_tabs
	case .Mock_Surface:
		return true
	}
	return false
}

// Returns true when `app_name` identifies a user web browser whose pre-existing desktop
// windows may hold the person's live tabs and must never be closed by `cua_close`.
cua_is_browser_app_name :: proc(app_name: string) -> bool {
	s := strings.to_lower(strings.trim_space(app_name), context.temp_allocator)
	if len(s) == 0 do return false
	switch s {
	case "helium", "google chrome", "chrome", "chromium", "safari",
	     "arc", "firefox", "brave", "brave browser", "dia",
	     "microsoft edge", "edge", "zen", "zen browser",
	     "vivaldi", "opera", "orion", "google chrome canary", "safari technology preview":
		return true
	}
	return false
}

// Zero-Trust User State Guard for `cua_close` on desktop `win:` surfaces:
// refuses closing any pre-existing human-owned browser/app window or quitting a user browser
// unless `force_user_window: true` is explicitly passed.
cua_desktop_close_allowed :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	close_app: bool,
	force_user_window := false,
	allocator := context.temp_allocator,
) -> (allowed: bool, reason: string) {
	if force_user_window do return true, ""
	is_browser := cua_is_browser_app_name(info.app_or_url)
	owned := reg != nil && info.window_id != 0 && (info.window_id in reg.agent_opened_windows)
	if is_browser {
		if close_app {
			return false, fmt.aprintf(
				"refused to quit browser %q because it may hold the person's open tabs; close individual agent tabs (tab:...) instead (or pass force_user_window:true)",
				info.app_or_url,
				allocator = allocator,
			)
		}
		if !owned {
			return false, fmt.aprintf(
				"refused to close pre-existing browser window %s (%s) so the person's open tabs stay safe; close individual agent tabs (tab:...) instead (or pass force_user_window:true)",
				info.id,
				info.app_or_url,
				allocator = allocator,
			)
		}
		return true, ""
	}
	if !owned {
		return false, fmt.aprintf(
			"refused to close pre-existing user window %s (%s) because it was not opened by this agent; pass force_user_window:true to override",
			info.id,
			info.app_or_url,
			allocator = allocator,
		)
	}
	return true, ""
}

Desktop_Close_Result :: struct {
	closed:     bool,
	save_sheet: bool,
	discarded:  bool,
	error_msg:  string,
}

Desktop_Close_Ops :: struct {
	issue_close:     proc(pid: i32, window_id: u32, close_app: bool, allocator := context.temp_allocator) -> (ok: bool, err: string),
	window_exists:   proc(window_id: u32) -> bool,
	read_nodes:      proc(pid: i32, window_id: u32, allocator := context.temp_allocator) -> []Ui_Node,
	press_node:      proc(pid: i32, window_id: u32, native_id: u64) -> bool,
	has_save_window: proc(pid: i32, window_id: u32) -> bool,
	sleep_ms:        proc(ms: int),
}

@(private = "file")
g_desktop_close_ops_override: ^Desktop_Close_Ops

cua_set_desktop_close_ops_override :: proc(ops: ^Desktop_Close_Ops) -> ^Desktop_Close_Ops {
	prev := g_desktop_close_ops_override
	g_desktop_close_ops_override = ops
	return prev
}

@(private = "file")
cua_normalize_sheet_label :: proc(label: string, allocator := context.temp_allocator) -> string {
	s := strings.to_lower(strings.trim_space(label), allocator)
	if strings.contains(s, "’") {
		s, _ = strings.replace_all(s, "’", "'", allocator)
	}
	if strings.contains(s, "…") {
		s, _ = strings.replace_all(s, "…", "...", allocator)
	}
	return s
}

cua_is_discard_button_label :: proc(label: string) -> bool {
	s := cua_normalize_sheet_label(label, context.temp_allocator)
	switch s {
	case "delete", "don't save", "dont save", "discard", "discard changes",
	     "revert changes", "close without saving", "delete...", "don't save...":
		return true
	}
	return false
}

cua_is_save_button_label :: proc(label: string) -> bool {
	s := cua_normalize_sheet_label(label, context.temp_allocator)
	switch s {
	case "save", "save...", "save as", "save as...":
		return true
	}
	return false
}

@(private = "file")
node_has_dialog_ancestor :: proc(nodes: []Ui_Node, idx: int) -> bool {
	cur := idx
	for hop := 0; hop < 16; hop += 1 {
		if cur < 0 || cur >= len(nodes) do return false
		if nodes[cur].role == .Dialog do return true
		p := int(nodes[cur].parent)
		if p <= 0 || p > len(nodes) || p - 1 == cur do return false
		cur = p - 1
	}
	return false
}

// Inspects AX nodes of a window (and/or its attached AXSheet) to detect a macOS
// unsaved-changes Save sheet and locate its discard button ("Delete" / "Don't Save").
cua_detect_save_sheet :: proc(nodes: []Ui_Node) -> (has_sheet: bool, discard_btn: ^Ui_Node) {
	if len(nodes) == 0 do return false, nil

	has_dialog := false
	dialog_mentions_save := false
	has_save_btn := false
	has_cancel_btn := false
	dialog_discard: ^Ui_Node = nil
	any_discard: ^Ui_Node = nil

	for i := 0; i < len(nodes); i += 1 {
		n := &nodes[i]
		if n.role == .Dialog {
			has_dialog = true
		}
		in_dialog := node_has_dialog_ancestor(nodes, i)
		norm := cua_normalize_sheet_label(n.label, context.temp_allocator)

		if n.role == .Button {
			if cua_is_save_button_label(norm) {
				has_save_btn = true
				if in_dialog do dialog_mentions_save = true
			} else if norm == "cancel" {
				has_cancel_btn = true
			} else if cua_is_discard_button_label(norm) {
				if in_dialog && dialog_discard == nil {
					dialog_discard = n
				}
				if any_discard == nil {
					any_discard = n
				}
			}
		} else if in_dialog && len(norm) > 0 {
			if strings.contains(norm, "save") || strings.contains(norm, "changes") || strings.contains(norm, "keep this") {
				dialog_mentions_save = true
			}
		}
	}

	if has_dialog && (dialog_discard != nil || dialog_mentions_save || has_save_btn) {
		has_sheet = true
	} else if any_discard != nil && (has_save_btn || has_cancel_btn) {
		has_sheet = true
	}

	if dialog_discard != nil {
		discard_btn = dialog_discard
	} else if has_sheet {
		discard_btn = any_discard
	}
	return has_sheet, discard_btn
}

@(private = "file")
cua_native_issue_close :: proc(pid: i32, window_id: u32, close_app: bool, allocator := context.temp_allocator) -> (ok: bool, err: string) {
	ebuf: [160]u8
	ok = cua_hal_close_window_or_app(pid, window_id, close_app, &ebuf[0], i32(len(ebuf)))
	if !ok {
		return false, strings.clone(cstr_buf_to_string(ebuf[:]), allocator)
	}
	return true, ""
}

@(private = "file")
cua_native_window_exists :: proc(window_id: u32) -> bool {
	if window_id == 0 do return false
	w: Cua_Window_Info
	return cua_hal_get_window_info(window_id, &w)
}

@(private = "file")
cua_native_has_save_sheet_window :: proc(pid: i32, window_id: u32) -> bool {
	if pid <= 0 do return false
	wins: [128]Cua_Window_Info
	n := cua_hal_list_windows(&wins[0], i32(len(wins)))
	for i in 0 ..< int(n) {
		w := &wins[i]
		if w.pid != pid || w.window_id == window_id || w.is_iphone_mirror do continue
		is_modal := w.layer == 3 || (w.layer >= 8 && w.layer <= 10)
		title := cua_normalize_sheet_label(cstr_buf_to_string(w.title[:]), context.temp_allocator)
		if title == "save" || title == "save..." {
			return true
		}
		if is_modal && w.is_onscreen && w.w >= 200 && w.h >= 80 && (len(title) == 0 || strings.contains(title, "save")) {
			return true
		}
	}
	return false
}

@(private = "file")
cua_native_read_close_nodes :: proc(pid: i32, window_id: u32, allocator := context.temp_allocator) -> []Ui_Node {
	raw := make([]Cua_Raw_Node, 96, context.temp_allocator)
	n := cua_hal_read_ax_tree(pid, window_id, &raw[0], i32(len(raw)), 10, 200)
	primary := n > 0 ? raw_nodes_to_ui(raw[:n], allocator) : nil
	if has_sh, disc := cua_detect_save_sheet(primary); has_sh && disc != nil {
		return primary
	}
	// If the Save sheet is a separate modal window on the same pid, inspect its AX tree too.
	wins: [128]Cua_Window_Info
	wn := cua_hal_list_windows(&wins[0], i32(len(wins)))
	for i in 0 ..< int(wn) {
		w := &wins[i]
		if w.pid != pid || w.window_id == window_id || w.is_iphone_mirror do continue
		is_modal := w.layer == 3 || (w.layer >= 8 && w.layer <= 10)
		title := cua_normalize_sheet_label(cstr_buf_to_string(w.title[:]), context.temp_allocator)
		if !is_modal && title != "save" && title != "save..." do continue
		mraw := make([]Cua_Raw_Node, 96, context.temp_allocator)
		mn := cua_hal_read_ax_tree(pid, w.window_id, &mraw[0], i32(len(mraw)), 10, 200)
		if mn <= 0 do continue
		mnodes := raw_nodes_to_ui(mraw[:mn], allocator)
		if has_sh2, _ := cua_detect_save_sheet(mnodes); has_sh2 {
			return mnodes
		}
	}
	return primary
}

@(private = "file")
cua_native_press_close_node :: proc(pid: i32, window_id: u32, native_id: u64) -> bool {
	if pid <= 0 || native_id == 0 do return false
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	if cua_hal_ax_press(pid, native_id) do return true
	rc := cua_hal_ax_click(pid, window_id, native_id, false, false, nil, 0)
	return rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED
}

@(private = "file")
cua_native_sleep_ms :: proc(ms: int) {
	if ms > 0 do time.sleep(time.Duration(ms) * time.Millisecond)
}

cua_desktop_close_ops_native :: proc() -> Desktop_Close_Ops {
	return Desktop_Close_Ops{
		issue_close     = cua_native_issue_close,
		window_exists   = cua_native_window_exists,
		read_nodes      = cua_native_read_close_nodes,
		press_node      = cua_native_press_close_node,
		has_save_window = cua_native_has_save_sheet_window,
		sleep_ms        = cua_native_sleep_ms,
	}
}

// Closes a desktop window/app with Zero-Trust ownership checks AND post-close verification:
// - Verifies the window actually disappeared instead of falsely returning `closed: true`
//   when macOS pops a modal Save sheet.
// - If a Save sheet appears:
//   * When the window is agent-owned (`owned_by_agent`) OR `discard_changes: true` was
//     explicitly passed, clicks the sheet's "Delete" / "Don't Save" button via AX and
//     verifies the window actually closes.
//   * When the window is NOT agent-owned and `discard_changes` is false, NEVER discards
//     user data — returns `{closed = false, save_sheet = true}`.
cua_close_desktop_window_with :: proc(
	ops: Desktop_Close_Ops,
	reg: ^Surface_Registry,
	info: Surface_Info,
	close_app: bool,
	force_user_window := false,
	discard_changes := false,
	allocator := context.temp_allocator,
) -> Desktop_Close_Result {
	if blocked, reason := self_guard_check_surface(info, allocator); blocked {
		return Desktop_Close_Result{error_msg = reason}
	}
	if allowed, reason := cua_desktop_close_allowed(reg, info, close_app, force_user_window, allocator); !allowed {
		return Desktop_Close_Result{error_msg = reason}
	}
	owned := registry_is_owned_surface(reg, info)

	ok, err := ops.issue_close(info.pid, info.window_id, close_app, allocator)
	if !ok {
		return Desktop_Close_Result{error_msg = err}
	}
	if info.window_id == 0 {
		return Desktop_Close_Result{closed = true}
	}

	can_discard := owned || discard_changes
	saw_sheet := false
	for attempt := 0; attempt < 9; attempt += 1 {
		if !ops.window_exists(info.window_id) {
			return Desktop_Close_Result{closed = true}
		}
		nodes := ops.read_nodes != nil ? ops.read_nodes(info.pid, info.window_id, context.temp_allocator) : nil
		has_sheet, discard_btn := cua_detect_save_sheet(nodes)
		sheet_win := ops.has_save_window != nil ? ops.has_save_window(info.pid, info.window_id) : false
		if has_sheet || sheet_win {
			saw_sheet = true
			if !can_discard {
				return Desktop_Close_Result{closed = false, save_sheet = true, discarded = false}
			}
			if discard_btn != nil && discard_btn.native_id != 0 && ops.press_node != nil {
				_ = ops.press_node(info.pid, info.window_id, discard_btn.native_id)
				for wait_i := 0; wait_i < 12; wait_i += 1 {
					if !ops.window_exists(info.window_id) {
						return Desktop_Close_Result{closed = true, save_sheet = true, discarded = true}
					}
					if ops.sleep_ms != nil do ops.sleep_ms(50)
				}
				return Desktop_Close_Result{closed = false, save_sheet = true, discarded = false}
			}
		}
		if ops.sleep_ms != nil do ops.sleep_ms(50)
	}

	if !ops.window_exists(info.window_id) {
		return Desktop_Close_Result{closed = true}
	}
	return Desktop_Close_Result{closed = false, save_sheet = saw_sheet, discarded = false}
}

cua_close_desktop_window :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	close_app: bool,
	force_user_window := false,
	discard_changes := false,
	allocator := context.temp_allocator,
) -> Desktop_Close_Result {
	ops := g_desktop_close_ops_override != nil ? g_desktop_close_ops_override^ : cua_desktop_close_ops_native()
	return cua_close_desktop_window_with(ops, reg, info, close_app, force_user_window, discard_changes, allocator)
}

// Zero-Trust Guard for destructive Cmd+W / Cmd+Q keystrokes on human-owned desktop windows.
cua_desktop_destructive_key_allowed :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	key: string,
	mods: u8,
	force_user_window := false,
	allocator := context.temp_allocator,
) -> (allowed: bool, reason: string) {
	if force_user_window || info.kind != .Desktop_Window do return true, ""
	modifier := "Cmd"
	when ODIN_OS == .Linux {
		if mods & 2 != 0 do modifier = "Ctrl"
		if mods & (8 | 2) == 0 do return true, ""
	} else {
		if mods & 8 == 0 do return true, ""
	}
	kl := strings.to_lower(strings.trim_space(key), context.temp_allocator)
	if kl != "w" && kl != "q" do return true, ""
	owned := reg != nil && info.window_id != 0 && (info.window_id in reg.agent_opened_windows)
	is_browser := cua_is_browser_app_name(info.app_or_url)
	if kl == "q" && (is_browser || !owned) {
		return false, fmt.aprintf(
			"refused destructive %s+Q on human-owned app %s (%s); pass force_user_window:true to override",
			modifier, info.id, info.app_or_url, allocator = allocator,
		)
	}
	if kl == "w" && !owned {
		return false, fmt.aprintf(
			"refused destructive %s+W on pre-existing user window %s (%s); pass force_user_window:true to override",
			modifier, info.id, info.app_or_url, allocator = allocator,
		)
	}
	return true, ""
}

// Zero-Trust Guard for destructive File > Close / App > Quit menu calls on human-owned windows.
cua_desktop_destructive_menu_allowed :: proc(
	reg: ^Surface_Registry,
	info: Surface_Info,
	menu_path: string,
	force_user_window := false,
	allocator := context.temp_allocator,
) -> (allowed: bool, reason: string) {
	if force_user_window || info.kind != .Desktop_Window do return true, ""
	leaf := strings.trim_space(menu_path)
	if idx := strings.last_index_byte(leaf, '>'); idx >= 0 && idx + 1 < len(leaf) {
		leaf = strings.trim_space(leaf[idx + 1:])
	}
	ll := strings.to_lower(leaf, context.temp_allocator)
	owned := reg != nil && info.window_id != 0 && (info.window_id in reg.agent_opened_windows)
	is_browser := cua_is_browser_app_name(info.app_or_url)
	is_quit := strings.has_prefix(ll, "quit") || strings.has_prefix(ll, "exit")
	is_close := ll == "close" || ll == "close window" || ll == "close all" || ll == "close tab"
	if is_quit && (is_browser || !owned) {
		return false, fmt.aprintf(
			"refused destructive menu %q on human-owned app %s (%s); pass force_user_window:true to override",
			menu_path, info.id, info.app_or_url, allocator = allocator,
		)
	}
	if is_close && !owned {
		return false, fmt.aprintf(
			"refused destructive menu %q on pre-existing user window %s (%s); pass force_user_window:true to override",
			menu_path, info.id, info.app_or_url, allocator = allocator,
		)
	}
	return true, ""
}

// Merges AX nodes with Vision/Reflex OCR nodes, skipping OCR boxes that already overlap
// an AX node with IoU >= SCENE_IOU_DEDUP_THRESHOLD so hybrid SwiftUI snapshots stay crisp.
merge_ax_and_ocr_nodes_dedup :: proc(
	ax_nodes: []Ui_Node,
	ocr_nodes: []Ui_Node,
	max_nodes: int,
	allocator := context.temp_allocator,
) -> []Ui_Node {
	cap_n := max_nodes > 0 ? max_nodes : MAX_NODES
	merged := make([dynamic]Ui_Node, 0, min(len(ax_nodes) + len(ocr_nodes), cap_n), allocator)
	for n in ax_nodes {
		if len(merged) >= cap_n do break
		append(&merged, n)
	}
	for on in ocr_nodes {
		if len(merged) >= cap_n do break
		dup := false
		if on.bounds.w > 0 && on.bounds.h > 0 {
			for ax in ax_nodes {
				if ax.bounds.w <= 0 || ax.bounds.h <= 0 do continue
				if scene_rect_iou(ax.bounds, on.bounds) >= SCENE_IOU_DEDUP_THRESHOLD {
					dup = true
					break
				}
			}
		}
		if !dup do append(&merged, on)
	}
	return merged[:]
}

registry_add_mock :: proc(
	reg: ^Surface_Registry,
	id: string,
	kind: Surface_Kind,
	title: string,
	app_or_url: string,
	nodes: []Ui_Node,
) {
	m := Mock_Surface_State{
		info = Surface_Info{
			id         = strings.clone(id),
			kind       = kind,
			title      = strings.clone(title),
			app_or_url = strings.clone(app_or_url),
			viewport_w = 1280,
			viewport_h = 800,
		},
		nodes = make([dynamic]Ui_Node, 0, len(nodes)),
	}
	for n in nodes {
		c := n
		c.label = strings.clone(n.label)
		c.value = strings.clone(n.value)
		c.automation_id = len(n.automation_id) > 0 ? strings.clone(n.automation_id) : ""
		c.url = len(n.url) > 0 ? strings.clone(n.url) : ""
		append(&m.nodes, c)
	}
	append(&reg.mocks, m)
}

registry_find_mock :: proc(reg: ^Surface_Registry, id: string) -> ^Mock_Surface_State {
	for &m in reg.mocks {
		if m.info.id == id do return &m
	}
	return nil
}

registry_list_surfaces :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	filter := "",
	allocator := context.temp_allocator,
	only_prefix := "",
) -> [dynamic]Surface_Info {
	out := make([dynamic]Surface_Info, 0, 32, allocator)
	f_low := strings.to_lower(strings.trim_space(filter), context.temp_allocator)

	matches_filter :: proc(info: Surface_Info, f_low: string) -> bool {
		if len(f_low) == 0 do return true
		if strings.contains(strings.to_lower(info.id, context.temp_allocator), f_low) do return true
		if strings.contains(strings.to_lower(info.title, context.temp_allocator), f_low) do return true
		if strings.contains(strings.to_lower(info.app_or_url, context.temp_allocator), f_low) do return true
		if strings.contains(surface_kind_str(info.kind), f_low) do return true
		return false
	}

	for m in reg.mocks {
		info := m.info
		info.leased_by = sm != nil ? session_owner_of(sm, info.id) : ""
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}
	if reg.mock_only do return out
	want :: proc(only, prefix: string) -> bool {
		return len(only) == 0 || only == prefix
	}

	tab_port := 0
	if want(only_prefix, "tab") {
		tab_port = ab_find_running()
		if tab_port == 0 && len(os.get_env("DIRI_CUA_CDP_PORT", context.temp_allocator)) == 0 {
			tab_port = reg.cdp_port
		}
	}
	tabs := tab_port > 0 ? cdp_list_tabs(tab_port, context.temp_allocator) : nil
	for t in tabs {
		info := t
		info.leased_by = sm != nil ? session_owner_of(sm, info.id) : ""
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.ws_url = strings.clone(info.ws_url, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}

	// macOS desktop windows + sheets/dialogs + off-Space + iPhone Mirroring (128 cap)
	wins: [128]Cua_Window_Info
	wn: i32 = 0
	if want(only_prefix, "win") || want(only_prefix, "mirror") {
		wn = cua_hal_list_windows(&wins[0], i32(len(wins)))
	}
	for i := 0; i < int(wn); i += 1 {
		w := wins[i]
		kind := w.is_iphone_mirror ? Surface_Kind.Iphone_Mirror : Surface_Kind.Desktop_Window
		prefix := w.is_iphone_mirror ? "mirror" : "win"
		sid := fmt.tprintf("%s:%d", prefix, w.window_id)
		info := Surface_Info{
			id           = sid,
			kind         = kind,
			title        = cstr_buf_to_string(w.title[:]),
			app_or_url   = cstr_buf_to_string(w.app_name[:]),
			bundle_id    = cstr_buf_to_string(w.bundle_id[:]),
			pid          = w.pid,
			window_id    = w.window_id,
			display_id   = vdisp_id_for_window_rect(w.x, w.y, w.w, w.h),
			layer        = w.layer,
			viewport_w   = w.w,
			viewport_h   = w.h,
			is_off_space = w.is_off_space,
			is_chromium  = w.is_chromium,
			leased_by    = sm != nil ? session_owner_of(sm, sid) : "",
		}
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.bundle_id = strings.clone(info.bundle_id, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}

	sims: [16]Cua_Sim_Info
	sn: i32 = 0
	if want(only_prefix, "sim") && cua_sim_any_booted() {
		sn = cua_sim_list(&sims[0], i32(len(sims)))
	}
	for i := 0; i < int(sn); i += 1 {
		s := sims[i]
		if !s.booted do continue
		udid := cstr_buf_to_string(s.udid[:])
		sid := fmt.tprintf("sim:%s", udid)
		info := Surface_Info{
			id         = sid,
			kind       = .Ios_Simulator,
			title      = cstr_buf_to_string(s.name[:]),
			app_or_url = cstr_buf_to_string(s.runtime[:]),
			udid       = udid,
			viewport_w = 393,
			viewport_h = 852,
			leased_by  = sm != nil ? session_owner_of(sm, sid) : "",
		}
		if !matches_filter(info, f_low) do continue
		info.id = strings.clone(info.id, allocator)
		info.title = strings.clone(info.title, allocator)
		info.app_or_url = strings.clone(info.app_or_url, allocator)
		info.udid = strings.clone(info.udid, allocator)
		info.leased_by = strings.clone(info.leased_by, allocator)
		append(&out, info)
	}

	return out
}

registry_resolve_surface :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	allocator := context.temp_allocator,
) -> (Surface_Info, bool) {
	// Fast O(1) direct lookup for desktop & iPhone Mirroring windows (avoids enumerating all macOS windows!).
	pref := surface_id_prefix(surface_id)
	if !reg.mock_only && (pref == "win" || pref == "mirror") {
		if colon := strings.index_byte(surface_id, ':'); colon > 0 {
			if wid_i, ok_w := strconv.parse_int(surface_id[colon + 1:]); ok_w && wid_i > 0 {
				w: Cua_Window_Info
				if cua_hal_get_window_info(u32(wid_i), &w) {
					kind := w.is_iphone_mirror || pref == "mirror" ? Surface_Kind.Iphone_Mirror : Surface_Kind.Desktop_Window
					return Surface_Info{
						id           = strings.clone(surface_id, allocator),
						kind         = kind,
						title        = strings.clone(cstr_buf_to_string(w.title[:]), allocator),
						app_or_url   = strings.clone(cstr_buf_to_string(w.app_name[:]), allocator),
						bundle_id    = strings.clone(cstr_buf_to_string(w.bundle_id[:]), allocator),
						pid          = w.pid,
						window_id    = w.window_id,
						display_id   = vdisp_id_for_window_rect(w.x, w.y, w.w, w.h),
						layer        = w.layer,
						viewport_w   = w.w,
						viewport_h   = w.h,
						is_off_space = w.is_off_space,
						is_chromium  = w.is_chromium,
						leased_by    = sm != nil ? strings.clone(session_owner_of(sm, surface_id), allocator) : "",
					}, true
				}
				return {}, false
			}
		}
	}

	all := registry_list_surfaces(reg, sm, "", context.temp_allocator, only_prefix = pref)
	for info in all {
		if info.id == surface_id {
			res := info
			res.id = strings.clone(info.id, allocator)
			res.title = strings.clone(info.title, allocator)
			res.app_or_url = strings.clone(info.app_or_url, allocator)
			res.ws_url = strings.clone(info.ws_url, allocator)
			res.udid = strings.clone(info.udid, allocator)
			res.leased_by = strings.clone(info.leased_by, allocator)
			return res, true
		}
	}
	return {}, false
}

clamp_filmstrip_params :: proc(frames, interval_ms: int) -> (clamped_frames: int, clamped_interval_ms: int) {
	if frames <= 1 do return 1, 600
	cf := clamp(frames, 2, 4)
	ci := clamp(interval_ms > 0 ? interval_ms : 600, 150, 2000)
	return cf, ci
}

// Captures a Desktop, iPhone Mirroring, or iOS Simulator surface as a base64 JPEG
// with optional Set-of-Marks `@ref` overlays (or a 2..4 frame horizontal filmstrip on mirror:).
registry_capture_screenshot :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
	annotate := false,
	max_dim := 1280,
	allocator := context.allocator,
	frames := 1,
	interval_ms := 600,
) -> (text: string, image_b64: string, err_msg: string) {
	sess, lerr := session_acquire(sm, surface_id, agent_id)
	if lerr != "" do return "", "", lerr

	info, found := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator)
	if !found do return "", "", fmt.tprintf("surface not found: %s", surface_id)
	trace_app(info.app_or_url)

	tprev := trace_switch_to(.Shot)
	defer trace_leave(tprev)

	raw_ptr: [^]u8 = nil
	w, h: i32 = 0, 0
	n: i32 = 0
	cf, ci := clamp_filmstrip_params(frames, interval_ms)
	is_filmstrip := info.kind == .Iphone_Mirror && cf >= 2

	if info.kind == .Ios_Simulator {
		cudid := strings.clone_to_cstring(info.udid, context.temp_allocator)
		n = cua_sim_capture_jpeg(cudid, i32(max_dim), 68, &raw_ptr, &w, &h)
	} else if info.kind == .Desktop_Window || info.kind == .Iphone_Mirror {
		som_boxes: [128]Cua_Som_Box
		som_n: i32 = 0
		if annotate && !is_filmstrip {
			if snap := session_curr_snapshot(sess); snap != nil {
				for node in snap.nodes {
					if int(som_n) >= len(som_boxes) do break
					if !node_is_interactive(node) do continue
					som_boxes[som_n] = Cua_Som_Box{node.bounds.x, node.bounds.y, node.bounds.w, node.bounds.h, node.ref}
					som_n += 1
				}
			}
		}
		if info.kind == .Iphone_Mirror {
			// Crop Device Hub / iPhone Mirroring screenshots tightly to the phone bezel (stripping
			// sidebar + dark canvas padding) for sharper creator profile/post inspection in fewer tokens.
			cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
			if is_filmstrip {
				strip_w := max_dim > 1440 ? 1440 : max(max_dim, 1280)
				n = cua_hal_capture_window_filmstrip_jpeg(info.window_id, i32(strip_w), 70, cx, cy, cw, ch, true, i32(cf), i32(ci), &raw_ptr, &w, &h)
			} else {
				n = cua_hal_capture_window_jpeg_region(info.window_id, i32(max_dim), 72, cx, cy, cw, ch, true, som_n > 0 ? &som_boxes[0] : nil, som_n, &raw_ptr, &w, &h)
			}
		} else {
			n = cua_hal_capture_window_jpeg(info.window_id, i32(max_dim), 68, som_n > 0 ? &som_boxes[0] : nil, som_n, &raw_ptr, &w, &h)
		}
	} else {
		return "", "", "screenshot is not supported for this surface"
	}

	if n <= 0 || raw_ptr == nil {
		return "", "", "screenshot failed (check Screen Recording permission for desktop/mirroring windows)"
	}
	defer cua_hal_free_bytes(raw_ptr)
	trace_delivery(is_filmstrip ? "sck_filmstrip_jpeg" : (annotate ? "sck_jpeg_som" : "sck_jpeg"))

	b64 := base64.encode(raw_ptr[:n], allocator = allocator)
	if is_filmstrip {
		return fmt.aprintf("[%s] filmstrip %d frames (%dms) %dx%d jpeg | %s", surface_id, cf, ci, w, h, info.app_or_url, allocator = allocator), b64, ""
	}
	note := annotate ? " annotated" : ""
	return fmt.aprintf("[%s] screenshot %dx%d jpeg%s | %s", surface_id, w, h, note, info.app_or_url, allocator = allocator), b64, ""
}

registry_observe_with_stats :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
	mode: Observe_Mode,
	max_nodes: int,
	allocator := context.allocator,
	find := "",
	interactive_only := false,
	role_filter := "",
) -> (text: string, stats: Ui_Diff_Stats, err_msg: string) {
	sess, lerr := session_acquire(sm, surface_id, agent_id)
	if lerr != "" do return "", {}, lerr

	info, found := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator)
	if !found do return "", {}, fmt.tprintf("surface not found: %s", surface_id)
	trace_app(info.app_or_url)
	find_trimmed := strings.trim_space(find)
	has_query := len(find_trimmed) > 0

	raw_nodes: []Ui_Node
	switch info.kind {
	case .Mock_Surface:
		if m := registry_find_mock(reg, surface_id); m != nil {
			raw_nodes = m.nodes[:]
		}

	case .Browser_Tab:
		cdp_nodes, ok := cdp_observe_tab(info.ws_url, context.temp_allocator)
		if !ok do return "", {}, "failed to observe Chrome tab via CDP"
		raw_nodes = cdp_nodes[:]

	case .Desktop_Window:
		if !reg.mock_only && info.window_id != 0 {
			_ = damage_settle_warm(info.window_id)
		}
		if mode == .Vision {
			sess.vision_mode = true
		} else if mode == .Tree {
			sess.vision_mode = false
		}
		use_vision := mode == .Vision || (mode == .Diff && sess.vision_mode)
		raw_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
		cnt: i32 = 0
		if !use_vision {
			c_query: cstring = has_query ? strings.clone_to_cstring(find_trimmed, context.temp_allocator) : nil
			cnt = cua_hal_read_ax_tree_ex(info.pid, info.window_id, &raw_buf[0], MAX_NODES, 24, 450, c_query)
		}
		ax_nodes := raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)
		// Smart Hybrid AX + Reflex/Vision ANE OCR:
		//  - When `use_vision` or (unfiltered and `< 3` non-chrome AX nodes): merge Reflex/Vision OCR.
		//  - When `has_query` is active, a small match count (0..2) is expected and must NOT trigger
		//    the sparse-AX Vision OCR fallback!
		content_cnt := count_content_nodes(ax_nodes)
		large_win := info.viewport_w >= 300 && info.viewport_h >= 300
		sparse_ax_reflex := !use_vision && !has_query && mode == .Tree && large_win && content_cnt < 6 && info.window_id != 0 && reflex_sidecar_daemon_listening()
		if use_vision || (!has_query && content_cnt < 3) || sparse_ax_reflex {
			ocr_nodes: []Ui_Node
			got_ocr := false
			used_reflex := false
			if info.window_id != 0 && (sparse_ax_reflex || reflex_sidecar_ready_for_wait()) {
				if sparse_ax_reflex {
					// Fuse ~25ms Reflex Vision OCR + Metal Sobel UI controls into the snapshot & Scene Graph!
					if gnodes, gok := reflex_sidecar_graph_dump(info.window_id, info.pid, 0, 0, 1, 1, true, MAX_NODES, context.temp_allocator); gok && len(gnodes) > 0 {
						ocr_nodes = gnodes
						got_ocr = true
						used_reflex = true
					} else if rnodes, rok := reflex_sidecar_ocr_nodes(info.window_id, info.pid, 0, 0, 1, 1, false, MAX_NODES, context.temp_allocator); rok && len(rnodes) > 0 {
						ocr_nodes = rnodes
						got_ocr = true
						used_reflex = true
					}
				} else if dnodes, dok := reflex_sidecar_ocr_delta(info.window_id, info.pid, 0, 0, 1, 1, false, MAX_NODES, context.temp_allocator); dok && len(dnodes) > 0 {
					ocr_nodes = dnodes
					got_ocr = true
					used_reflex = true
				}
			}
			if !got_ocr && (use_vision || content_cnt < 3) {
				ocr_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
				ocr_cnt := cua_hal_capture_window_ocr(info.window_id, 1280, 900, &ocr_buf[0], MAX_NODES)
				if ocr_cnt > 0 {
					ocr_nodes = raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator)
					got_ocr = true
				}
			}
			if got_ocr {
				trace_delivery(used_reflex ? (sparse_ax_reflex ? "reflex_sparse_ax_ocr" : "reflex_ocr_delta") : (len(ax_nodes) > 0 && !use_vision ? "hybrid_ax_ocr" : "vision_ocr"), false)
				if use_vision || len(ax_nodes) == 0 {
					raw_nodes = ocr_nodes
				} else {
					raw_nodes = merge_ax_and_ocr_nodes_dedup(ax_nodes, ocr_nodes, MAX_NODES, context.temp_allocator)
				}
			} else {
				raw_nodes = ax_nodes
			}
		} else {
			trace_delivery("ax_batched", false)
			raw_nodes = ax_nodes
		}

	case .Iphone_Mirror:
		if !reg.mock_only && info.window_id != 0 {
			_ = damage_settle_warm(info.window_id)
		}
		cua_sync_mirror_audio_for_surface(reg, surface_id)
		cx, cy, cw, ch, chrome := iphone_mirror_resolve_layout(info, mode, context.temp_allocator)
		ocr_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
		// Capture Device Hub / iPhone Mirroring at Retina scale; the macOS shim trims away
		// Device Hub's empty dark canvas margin before Vision OCR so small bio handles/emails
		// read crisply while keeping the OCR bitmap compact and fast.
		ocr_cnt := cua_hal_capture_window_ocr_region(info.window_id, 2200, 2000, cx, cy, cw, ch, &ocr_buf[0], MAX_NODES)
		ocr_nodes := mirror_filter_soft_keyboard(raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator), context.temp_allocator)
		if len(chrome) > 0 && mode != .Vision {
			trace_delivery("mirror_hybrid_ocr", false)
			merged := make([dynamic]Ui_Node, 0, min(len(ocr_nodes) + len(chrome), MAX_NODES), context.temp_allocator)
			for n in ocr_nodes do append(&merged, n)
			for n in chrome {
				if len(merged) >= MAX_NODES do break
				append(&merged, n)
			}
			raw_nodes = merged[:]
		} else {
			trace_delivery("vision_ocr", false)
			raw_nodes = ocr_nodes
		}

	case .Ios_Simulator:
		raw_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
		cudid := strings.clone_to_cstring(info.udid, context.temp_allocator)
		cnt := cua_sim_observe_ocr(cudid, &raw_buf[0], MAX_NODES)
		trace_delivery("vision_ocr", false)
		raw_nodes = raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)

	case .Remote_Proxy:
		return "", {}, "remote surface proxy requires an active host connection"
	}

	prev, curr := session_commit_snapshot(sess, info.kind, info.title, info.app_or_url, raw_nodes, max_nodes, find_trimmed, info.window_id)
	if mode == .Diff && prev != nil && len(find_trimmed) == 0 && len(role_filter) == 0 && !interactive_only {
		text, stats = format_snapshot_diff(prev, curr, allocator)
		return text, stats, ""
	}
	stats.added = len(curr.nodes)
	return format_snapshot_tree(curr, allocator, find, interactive_only, role_filter), stats, ""
}

registry_observe :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
	mode: Observe_Mode,
	max_nodes: int,
	allocator := context.allocator,
	find := "",
	interactive_only := false,
	role_filter := "",
) -> (text: string, err_msg: string) {
	t, _, e := registry_observe_with_stats(reg, sm, surface_id, agent_id, mode, max_nodes, allocator, find, interactive_only, role_filter)
	return t, e
}

@(private = "file")
emit_macos_overlay :: proc(sm: ^Session_Manager, info: Surface_Info, ev: Motion_Event) {
	if !sm.overlay_on do return
	if info.kind != .Desktop_Window && info.kind != .Iphone_Mirror do return
	oe := cursor_overlay_event(info, ev)
	cua_hal_cursor_overlay(&oe)
}

cursor_overlay_event :: proc(info: Surface_Info, ev: Motion_Event) -> Cua_Cursor_Overlay_Event {
	oe: Cua_Cursor_Overlay_Event
	oe.agent_slot = ev.agent_slot
	oe.kind = u8(ev.kind)
	oe.window_id = info.window_id
	oe.win_w = info.viewport_w
	oe.win_h = info.viewport_h
	oe.norm_x = clamp(ev.to_x, 0, 1)
	oe.norm_y = clamp(ev.to_y, 0, 1)
	oe.target_x = ev.target.x
	oe.target_y = ev.target.y
	oe.target_w = ev.target.w
	oe.target_h = ev.target.h
	oe.rgba = ev.rgba
	if ev.agent_name != DEFAULT_AGENT_ID {
		s := utf8_truncate_bytes(ev.agent_name, len(oe.agent_label) - 1)
		if len(s) > 0 do copy(oe.agent_label[:len(s)], s)
	}
	if len(ev.label) > 0 && (ev.target.w > 0.001 && ev.target.h > 0.001) {
		s := utf8_truncate_bytes(ev.label, len(oe.action_callout) - 1)
		if len(s) > 0 do copy(oe.action_callout[:len(s)], s)
	}
	return oe
}

is_irreversible_action_label :: proc(label: string) -> bool {
	s := strings.to_lower(strings.trim_space(label), context.temp_allocator)
	if len(s) == 0 do return false
	switch s {
	case "send", "send email", "send message", "delete", "delete permanently",
	     "remove permanently", "pay", "pay now", "purchase", "place order",
	     "submit payment", "confirm transfer", "publish":
		return true
	}
	return false
}

resolve_target_node :: proc(snap: ^Ui_Snapshot, ref: u16, role, name: string, nth := 0) -> (node: ^Ui_Node, err: string) {
	if ref > 0 {
		if n, nok := snapshot_find_ref(snap, ref); nok do return n, ""
		return nil, fmt.tprintf("unknown ref @%d (observe again)", ref)
	}
	if len(role) > 0 || len(name) > 0 {
		if n, nok := snapshot_find_semantic(snap, role, name, nth); nok do return n, ""
		return nil, fmt.tprintf("no element matches role=%q name=%q", role, name)
	}
	return nil, ""
}

@(private = "file")
resolve_spatial_target :: proc(
	snap: ^Ui_Snapshot,
	info: Surface_Info,
	role, name: string,
	nth: int,
	spatial: Spatial_Anchor,
	legacy_anchor := "",
	legacy_relation := "",
	target_kind := "",
) -> (node: ^Ui_Node, tx: f32, ty: f32, trect: Rect, label: string, ok: bool, err: string) {
	q := Scene_Query{
		role            = role,
		name            = name,
		nth             = nth,
		spatial         = spatial,
		legacy_anchor   = legacy_anchor,
		legacy_relation = legacy_relation,
		target_kind     = target_kind,
	}
	g := scene_graph_from_snapshot(snap, context.temp_allocator)
	m, mok := scene_graph_query(&g, q)
	if !mok {
		scene_graph_enrich_from_reflex(&g, info, q, context.temp_allocator)
		m, mok = scene_graph_query(&g, q)
	}
	if !mok {
		return nil, 0, 0, {}, "", false, fmt.tprintf(
			"no spatial target matched role=%q name=%q icon=%q (same_row_as=%q right_of=%q left_of=%q below=%q above=%q inside=%q near=%q)",
			role, name, spatial.icon,
			spatial.same_row_as, spatial.right_of, spatial.left_of,
			spatial.below, spatial.above, spatial.inside, spatial.near,
		)
	}
	if snap != nil && m.node.snap_idx >= 0 && m.node.snap_idx < len(snap.nodes) {
		node = &snap.nodes[m.node.snap_idx]
	} else if snap != nil && m.node.num_ref > 0 {
		if sn, snok := snapshot_find_ref(snap, m.node.num_ref); snok {
			node = sn
		}
	}
	return node, m.node.center_x, m.node.center_y, m.node.bounds, m.node.label, true, ""
}

registry_exec_action :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	sess: ^Agent_Session,
	snap: ^Ui_Snapshot,
	act: Action,
	harvested_out: ^[dynamic]string = nil,
	cached_info: ^Surface_Info = nil,
	batch_locked_input := false,
	used_locked_out: ^bool = nil,
	fast_path := Fast_Path_Mode.Off,
	guard_out: ^Target_Guard_Report = nil,
	guard_alloc := context.temp_allocator,
) -> (ok: bool, err_msg: string) {
	info: Surface_Info
	found: bool
	if cached_info != nil {
		info = cached_info^
		found = true
	} else {
		info, found = registry_resolve_surface(reg, sm, sess.surface_id, context.temp_allocator)
	}
	if !found do return false, fmt.tprintf("surface not found: %s", sess.surface_id)
	trace_app(info.app_or_url)

	if action_is_mutating(act) {
		if blocked, reason := self_guard_check_surface(info, context.temp_allocator); blocked {
			trace_delivery("self_guard_refused")
			return false, reason
		}
		if locked_input_should_enforce(info) {
			st := locked_input_probe_window(info.pid, info.window_id)
			if st.locked {
				op_kind, has_elem, opt_in := action_classify_locked_input(act, batch_locked_input)
				dec := decide_locked_input(st.locked, opt_in, op_kind, has_elem, st.target_onscreen, st.sibling_count)
				if !dec.allow {
					trace_delivery(dec.reason_code_str)
					return false, dec.detail
				}
				if dec.keys_only {
					if used_locked_out != nil do used_locked_out^ = true
					phys_keys := info.kind == .Iphone_Mirror
					#partial switch la in act {
					case Act_Key:
						if info.kind == .Desktop_Window || info.kind == .Iphone_Mirror {
							if allowed, reason := cua_desktop_destructive_key_allowed(reg, info, la.key, la.mods, la.force_user_window, context.temp_allocator); !allowed {
								trace_delivery("ownership_guard_refused")
								return false, reason
							}
						}
						res := locked_input_deliver_key(info.pid, info.window_id, la.key, la.mods, phys_keys)
						if len(res.method) > 0 do trace_delivery(res.method)
						trace_verified(false)
						return res.ok, res.err
					case Act_Fill:
						res := locked_input_deliver_fill(info.pid, info.window_id, la, phys_keys)
						if len(res.method) > 0 do trace_delivery(res.method)
						trace_verified(false)
						return res.ok, res.err
					}
					trace_delivery("screen_locked")
					return false, "screen_locked: action is not supported on the keys-only locked-screen path"
				}
			}
		}
	}

	target_node: ^Ui_Node = nil
	tx: f32 = sess.last_x
	ty: f32 = sess.last_y
	trect: Rect
	mkind := Motion_Kind.Move
	mlabel := ""
	resolved_act := act

	switch a in act {
	case Act_Click:
		mkind = .Click
		if a.ref == 0 && (spatial_anchor_active(a.spatial) || (len(a.anchor) > 0 && len(a.relation) > 0)) {
			n, sx, sy, sbox, slbl, sok, serr := resolve_spatial_target(
				snap, info, a.role, a.name, a.nth, a.spatial, a.anchor, a.relation, a.target_kind,
			)
			if !sok do return false, serr
			target_node = n
			tx, ty = sx, sy
			trect = sbox
			mlabel = len(a.callout) > 0 ? a.callout : (len(slbl) > 0 ? slbl : (len(a.spatial.icon) > 0 ? a.spatial.icon : a.anchor))
		} else if len(a.prompt) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
			grounded := false
			if info.kind == .Iphone_Mirror {
				if rx, ry, rbox, rok := mirror_reflex_ground_control(info, a.prompt); rok {
					tx, ty = rx, ry
					trect = rbox
					mlabel = len(a.callout) > 0 ? a.callout : a.prompt
					grounded = true
				}
			}
			if !grounded {
				if rx, ry, rbox, rok := reflex_sidecar_locate_box(info.window_id, info.pid, a.prompt); rok {
					tx, ty = rx, ry
					trect = rbox
					mlabel = len(a.callout) > 0 ? a.callout : a.prompt
					grounded = true
				}
			}
			if !grounded {
				if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
					n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, a.nth)
					if len(rerr) > 0 do return false, rerr
					target_node = n
					tx, ty = rect_center(n.bounds)
					trect = n.bounds
					mlabel = len(a.callout) > 0 ? a.callout : n.label
				} else {
					return false, "visual prompt target not found (install Reflex in Settings > Computer use on Apple Silicon)"
				}
			}
		} else if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
			n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, a.nth)
			if len(rerr) > 0 {
				// Optional Apple Silicon Reflex fallback when AX/OCR snapshot misses a pixel-only
				// label or unlabeled iOS icon/control: try bezel-scoped live 120 Hz Vision ANE OCR
				// first, then 6ms ANE semantic grounding (`locate_box` / `ane_locate_batch`).
				// Zero effect on Windows, Linux, Intel Mac, or Apple Silicon Macs without diri-reflex.
				if a.ref == 0 && len(a.name) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
					if info.kind == .Iphone_Mirror {
						cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
						if rx, ry, rbox, rok := reflex_sidecar_ocr_locate_box(info.window_id, info.pid, a.name, cx, cy, cw, ch); rok {
							tx, ty = rx, ry
							trect = rbox
							mlabel = len(a.callout) > 0 ? a.callout : a.name
							break
						}
						if rx, ry, rbox, rok := mirror_reflex_ground_control(info, a.name); rok {
							tx, ty = rx, ry
							trect = rbox
							mlabel = len(a.callout) > 0 ? a.callout : a.name
							break
						}
					} else {
						if rx, ry, rbox, rok := reflex_sidecar_ocr_locate_box(info.window_id, info.pid, a.name); rok {
							tx, ty = rx, ry
							trect = rbox
							mlabel = len(a.callout) > 0 ? a.callout : a.name
							break
						}
						if len(a.role) == 0 {
							if rx, ry, rbox, rok := reflex_sidecar_locate_box(info.window_id, info.pid, a.name); rok {
								tx, ty = rx, ry
								trect = rbox
								mlabel = len(a.callout) > 0 ? a.callout : a.name
								break
							}
						}
					}
				}
				return false, rerr
			}
			target_node = n
			tx, ty = rect_center(n.bounds)
			trect = n.bounds
			mlabel = len(a.callout) > 0 ? a.callout : n.label
		} else if info.kind == .Iphone_Mirror && a.phone_coords {
			tx, ty = iphone_mirror_map_phone_point(info, a.x, a.y)
			if len(a.callout) > 0 do mlabel = a.callout
		} else {
			tx, ty = a.x, a.y
			if len(a.callout) > 0 do mlabel = a.callout
		}
	case Act_Fill:
		mkind = .Fill
		if a.ref == 0 && spatial_anchor_active(a.spatial) {
			n, sx, sy, sbox, slbl, sok, serr := resolve_spatial_target(snap, info, a.role, a.name, a.nth, a.spatial)
			if !sok do return false, serr
			target_node = n
			tx, ty = sx, sy
			trect = sbox
			mlabel = slbl
		} else if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
			n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, a.nth)
			if len(rerr) > 0 {
				if a.ref == 0 && len(a.name) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
					if info.kind == .Iphone_Mirror {
						cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
						if rx, ry, rbox, rok := reflex_sidecar_ocr_locate_box(info.window_id, info.pid, a.name, cx, cy, cw, ch); rok {
							tx, ty = rx, ry
							trect = rbox
							mlabel = a.name
							break
						}
						if rx, ry, rbox, rok := mirror_reflex_ground_control(info, a.name); rok {
							tx, ty = rx, ry
							trect = rbox
							mlabel = a.name
							break
						}
					} else {
						if rx, ry, rbox, rok := reflex_sidecar_ocr_locate_box(info.window_id, info.pid, a.name); rok {
							tx, ty = rx, ry
							trect = rbox
							mlabel = a.name
							break
						}
						if rx, ry, rbox, rok := reflex_sidecar_locate_box(info.window_id, info.pid, a.name); rok {
							tx, ty = rx, ry
							trect = rbox
							mlabel = a.name
							break
						}
					}
				}
				return false, rerr
			}
			target_node = n
			tx, ty = rect_center(n.bounds)
			trect = n.bounds
			mlabel = n.label
		} else if len(a.select_text) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
			if _, _, ex, ey, sbox, sok := reflex_sidecar_ocr_span(info.window_id, info.pid, a.select_text, 0, 0, 1, 1, a.nth); sok {
				tx, ty = ex, ey
				trect = sbox
				mlabel = a.select_text
			}
		}
	case Act_Hover:
		mkind = .Move
		if a.ref == 0 && spatial_anchor_active(a.spatial) {
			n, sx, sy, sbox, slbl, sok, serr := resolve_spatial_target(snap, info, a.role, a.name, 0, a.spatial)
			if !sok do return false, serr
			target_node = n
			tx, ty = sx, sy
			trect = sbox
			mlabel = slbl
		} else if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
			n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, 0)
			if len(rerr) > 0 do return false, rerr
			target_node = n
			tx, ty = rect_center(n.bounds)
			trect = n.bounds
			mlabel = n.label
		} else {
			tx, ty = a.x, a.y
		}
	case Act_Clear:
		mkind = .Fill
		if a.ref == 0 && spatial_anchor_active(a.spatial) {
			n, sx, sy, sbox, slbl, sok, serr := resolve_spatial_target(snap, info, a.role, a.name, 0, a.spatial)
			if !sok do return false, serr
			target_node = n
			tx, ty = sx, sy
			trect = sbox
			mlabel = slbl
		} else if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
			n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, 0)
			if len(rerr) > 0 do return false, rerr
			target_node = n
			tx, ty = rect_center(n.bounds)
			trect = n.bounds
			mlabel = n.label
		}
	case Act_Select:
		mkind = .Click
		if a.ref == 0 && spatial_anchor_active(a.spatial) {
			n, sx, sy, sbox, slbl, sok, serr := resolve_spatial_target(snap, info, a.role, a.name, a.nth, a.spatial)
			if !sok do return false, serr
			target_node = n
			tx, ty = sx, sy
			trect = sbox
			mlabel = slbl
		} else if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
			n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, a.nth)
			if len(rerr) > 0 do return false, rerr
			target_node = n
			tx, ty = rect_center(n.bounds)
			trect = n.bounds
			mlabel = n.label
		}
	case Act_Scroll:
		mkind = .Scroll
		scroll_atlas_advance(&sess.atlas, scroll_atlas_delta_from_scroll(a.dy, info.viewport_h))
		if a.ref > 0 {
			if n, nok := snapshot_find_ref(snap, a.ref); nok {
				target_node = n
				tx, ty = rect_center(n.bounds)
				trect = n.bounds
			}
		}
	case Act_Scroll_To:
		mkind = .Scroll
		if info.kind == .Mock_Surface && len(a.name) > 0 {
			if snap != nil {
				if _, ok_now := snapshot_find_semantic(snap, "", a.name, 0); ok_now {
					return true, ""
				}
			}
			if a.use_atlas {
				if am := scroll_atlas_find(&sess.atlas, a.name); am.found {
					_, _, step_dy := scroll_atlas_plan_jump(am.delta_pages, info.viewport_h)
					scroll_atlas_advance(&sess.atlas, am.delta_pages)
					if m := registry_find_mock(reg, sess.surface_id); m != nil {
						m.scroll_y = max(f32(0), m.scroll_y + step_dy)
					}
					return true, ""
				}
			}
		}
		if info.kind == .Desktop_Window && len(a.name) > 0 && a.ref == 0 {
			if snap != nil {
				if _, ok_now := snapshot_find_semantic(snap, "", a.name, 0); ok_now {
					return true, ""
				}
			}
			// Consult live Scroll_Atlas first for bidirectional delta jump in 1–2 dead-stop scrolls.
			eff_dir := a.direction
			max_tries := a.max_scrolls > 0 ? min(a.max_scrolls, 12) : 5
			step_dy: f32 = strings.equal_fold(strings.trim_space(eff_dir), "up") ? -520.0 : 520.0
			if a.use_atlas {
				if am := scroll_atlas_find(&sess.atlas, a.name); am.found {
					jdir, jsteps, jdy := scroll_atlas_plan_jump(am.delta_pages, info.viewport_h)
					if jsteps > 0 {
						eff_dir = jdir
						max_tries = max(jsteps + 1, 2)
						step_dy = jdy
					}
				}
			}
			for _ in 0 ..< max_tries {
				g := coord_pid_lock(info.pid)
				_ = cua_hal_ax_scroll(info.pid, info.window_id, 0, 0.5, 0.5, 0, step_dy, nil, 0)
				coord_pid_unlock(g)
				scroll_atlas_advance(&sess.atlas, scroll_atlas_delta_from_scroll(step_dy, info.viewport_h))
				time.sleep(80 * time.Millisecond)
				_, _ = registry_observe(reg, sm, sess.surface_id, sess.agent_id, .Tree, MAX_NODES, context.temp_allocator)
				if cur_s := session_curr_snapshot(sess); cur_s != nil {
					if _, found_d := snapshot_find_semantic(cur_s, "", a.name, 0); found_d {
						return true, ""
					}
				}
			}
			return false, fmt.tprintf("%q not found after %d scrolls (%s)", a.name, max_tries, eff_dir)
		}
		if info.kind == .Iphone_Mirror && len(a.name) > 0 {
			// Auto-scroll mirrored iPhone lists (e.g. TikTok Usuarios) until `name` (or | alternatives)
			// appears in OCR so 50-creator skill batches work smoothly across scrolled pages.
			if snap != nil {
				if _, ok_now := snapshot_find_semantic(snap, "", a.name, 0); ok_now {
					return true, ""
				}
			}
			cx, cy, cw, ch, chrome := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
			// When there is no cached snapshot yet, check Fast OCR first (~35ms, with confusable matching)
			// before falling back to Accurate OCR (~250ms) so warm list targets resolve immediately.
			if snap == nil {
				fast_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
				fast_cnt := cua_hal_capture_window_ocr_region_fast(info.window_id, 2200, 2000, cx, cy, cw, ch, &fast_buf[0], MAX_NODES)
				if fast_cnt > 0 {
					filtered := mirror_filter_soft_keyboard(raw_nodes_to_ui(fast_buf[:fast_cnt], context.temp_allocator), context.temp_allocator)
					tmp_snap: Ui_Snapshot
					tmp_snap.nodes = filtered
					if _, found_fast := snapshot_find_semantic(&tmp_snap, "", a.name, 0); found_fast {
						mirror_commit_ocr_nodes(sess, info, filtered, chrome)
						return true, ""
					}
				}
			}
			// Before scrolling away, verify the current screen once with Accurate OCR in case
			// the previous Fast OCR snapshot misread a glyph (e.g. "1" vs "l" in a handle) or
			// captured right before a row settled. Zero cost when Fast OCR already matched above!
			{
				acc_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
				acc_cnt := cua_hal_capture_window_ocr_region(info.window_id, 2200, 2000, cx, cy, cw, ch, &acc_buf[0], MAX_NODES)
				if acc_cnt > 0 {
					filtered := mirror_filter_soft_keyboard(raw_nodes_to_ui(acc_buf[:acc_cnt], context.temp_allocator), context.temp_allocator)
					tmp_snap: Ui_Snapshot
					tmp_snap.nodes = filtered
					if _, found_now := snapshot_find_semantic(&tmp_snap, "", a.name, 0); found_now {
						mirror_commit_ocr_nodes(sess, info, filtered, chrome)
						return true, ""
					}
				}
			}
			max_tries := a.max_scrolls > 0 ? min(a.max_scrolls, 12) : 5
			eff_dir := a.direction
			if a.use_atlas {
				if am := scroll_atlas_find(&sess.atlas, a.name); am.found {
					jdir, jsteps, _ := scroll_atlas_plan_jump(am.delta_pages, info.viewport_h)
					if jsteps > 0 {
						eff_dir = jdir
						max_tries = max(jsteps + 1, 2)
					}
				}
			}
			scroll_dy := mirror_scroll_to_dy(eff_dir)
			use_reflex_scroll_ocr := reflex_sidecar_ready_for_wait() && reflex_sidecar_session_open(info.window_id, info.pid)
			for _ in 0 ..< max_tries {
				x0, y0, x1, y1 := iphone_mirror_scroll_coords(snap, info.app_or_url, nil, 0, 0, 0, scroll_dy)
				_ = hid_post_swipe_locked(info.pid, info.window_id, x0, y0, x1, y1, 240, false)
				scroll_atlas_advance(&sess.atlas, scroll_atlas_delta_from_swipe(y0, y1))
				_ = mirror_wait_frame_settle(info.window_id, cx, cy, cw, ch, 15, 220, info.pid)
				raw_ui: []Ui_Node
				got_ui := false
				if use_reflex_scroll_ocr {
					if rnodes, rok := reflex_sidecar_ocr_delta(info.window_id, info.pid, cx, cy, cw, ch, false, MAX_NODES, context.temp_allocator); rok {
						raw_ui = rnodes
						got_ui = len(rnodes) > 0
					} else {
						use_reflex_scroll_ocr = false
					}
				}
				if !got_ui {
					ocr_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
					ocr_cnt := cua_hal_capture_window_ocr_region_fast(info.window_id, 2200, 2000, cx, cy, cw, ch, &ocr_buf[0], MAX_NODES)
					if ocr_cnt > 0 {
						raw_ui = raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator)
						got_ui = true
					}
				}
				if got_ui {
					filtered := mirror_filter_soft_keyboard(raw_ui, context.temp_allocator)
					scroll_atlas_index_nodes(&sess.atlas, filtered, 0)
					tmp_snap: Ui_Snapshot
					tmp_snap.nodes = filtered
					if _, found_n := snapshot_find_semantic(&tmp_snap, "", a.name, 0); found_n {
						mirror_commit_ocr_nodes(sess, info, filtered, chrome)
						return true, ""
					}
				}
			}
			return false, fmt.tprintf("%q not found after %d scrolls", a.name, max_tries)
		}
		if a.ref > 0 {
			if n, nok := snapshot_find_ref(snap, a.ref); nok {
				target_node = n
				tx, ty = rect_center(n.bounds)
				trect = n.bounds
			} else {
				return false, fmt.tprintf("unknown ref @%d", a.ref)
			}
		}
	case Act_Scroll_To_Top:
		mkind = .Scroll
		scroll_atlas_reset(&sess.atlas)
		if info.kind == .Iphone_Mirror {
			cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
			pre_hash := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
			sx, sy := iphone_mirror_map_phone_point(info, 0.50, 0.062)
			_ = hid_post_mouse_locked(info.pid, info.window_id, sx, sy, false, false, false, nil, 0)
			changed, cur_hash := mirror_wait_frame_change(info.window_id, cx, cy, cw, ch, pre_hash, 20, 250)
			if changed {
				_ = mirror_wait_frame_settle(info.window_id, cx, cy, cw, ch, 15, 220, info.pid)
				trace_delivery("skylight_scroll_to_top_tap")
				return true, ""
			}
			// Fallback when status-bar tap had no effect: up to 2 fast upward flick swipes (finger drags down).
			fx0, fy0 := iphone_mirror_map_phone_point(info, 0.50, 0.24)
			fx1, fy1 := iphone_mirror_map_phone_point(info, 0.50, 0.82)
			last_h := cur_hash != 0 ? cur_hash : pre_hash
			for _ in 0 ..< 2 {
				_ = hid_post_swipe_locked(info.pid, info.window_id, fx0, fy0, fx1, fy1, 140, true)
				time.sleep(60 * time.Millisecond)
				_ = mirror_wait_frame_settle(info.window_id, cx, cy, cw, ch, 15, 260, info.pid)
				nh := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
				if last_h != 0 && nh != 0 && nh == last_h do break
				last_h = nh
			}
			trace_delivery("skylight_scroll_to_top_flick")
			return true, ""
		}
	case Act_Harvest_List:
		mkind = .Scroll
		if info.kind == .Iphone_Mirror {
			max_pages := clamp(a.max_pages > 0 ? a.max_pages : 5, 1, 15)
			scroll_dy := mirror_scroll_to_dy(a.direction)
			cx, cy, cw, ch, chrome := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
			seen := make(map[string]bool, 64, context.temp_allocator)
			last_filtered: []Ui_Node
			last_snap := snap != nil ? snap^ : Ui_Snapshot{}
			use_reflex_harvest := reflex_sidecar_daemon_listening() && reflex_sidecar_session_open(info.window_id, info.pid)

			capture_page :: proc(info: Surface_Info, cx, cy, cw, ch: f32, use_reflex: ^bool) -> []Ui_Node {
				if use_reflex^ {
					if rnodes, rok := reflex_sidecar_ocr_delta(info.window_id, info.pid, cx, cy, cw, ch, false, MAX_NODES, context.temp_allocator); rok && len(rnodes) > 0 {
						return mirror_filter_soft_keyboard(rnodes, context.temp_allocator)
					}
					use_reflex^ = false
				}
				ocr_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
				ocr_cnt := cua_hal_capture_window_ocr_region_fast(info.window_id, 2200, 2000, cx, cy, cw, ch, &ocr_buf[0], MAX_NODES)
				if ocr_cnt <= 0 do return nil
				return mirror_filter_soft_keyboard(raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator), context.temp_allocator)
			}

			prev_hash := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
			stagnant_pages := 0
			for page := 0; page < max_pages; page += 1 {
				if page > 0 {
					x0, y0, x1, y1 := mirror_harvest_swipe_coords(&last_snap, info.app_or_url, cx, cy, cw, ch, a.direction, scroll_dy)
					_ = hid_post_swipe_locked(info.pid, info.window_id, x0, y0, x1, y1, 220, false)
					scroll_atlas_advance(&sess.atlas, scroll_atlas_delta_from_swipe(y0, y1))
					// Wait for Device Hub / iPhone Mirroring stream to actually deliver a new frame
					// (USB/WiFi video latency is ~60-140ms) before testing settle or end-of-list!
					changed, nh := mirror_wait_frame_change(info.window_id, cx, cy, cw, ch, prev_hash, 20, 340)
					if !changed && prev_hash != 0 {
						// Retry once in case the mirrored touch dropped during list re-layout.
						_ = hid_post_swipe_locked(info.pid, info.window_id, x0, y0, x1, y1, 240, false)
						changed, nh = mirror_wait_frame_change(info.window_id, cx, cy, cw, ch, prev_hash, 20, 340)
						if !changed {
							break // Hit end of list
						}
					}
					_ = mirror_wait_frame_settle(info.window_id, cx, cy, cw, ch, 20, 260, info.pid)
					settled_hash := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
					if settled_hash != 0 {
						prev_hash = settled_hash
					} else if nh != 0 {
						prev_hash = nh
					}
				}
				filtered := capture_page(info, cx, cy, cw, ch, &use_reflex_harvest)
				if len(filtered) > 0 {
					scroll_atlas_index_nodes(&sess.atlas, filtered, prev_hash)
					last_filtered = filtered
					last_snap.nodes = filtered
					rows := mirror_harvest_extract_rows(filtered, true, context.temp_allocator)
					seen_before := len(seen)
					if harvested_out != nil {
						mirror_harvest_dedup_append(harvested_out, &seen, rows)
					} else {
						for r in rows { seen[r] = true }
					}
					if page > 0 {
						if len(seen) == seen_before {
							stagnant_pages += 1
							if stagnant_pages >= 2 {
								break // Rubber-band overscroll at bottom of list (0 new rows across 2 pages)
							}
						} else {
							stagnant_pages = 0
						}
					}
					if len(a.stop_text) > 0 {
						if _, stop_hit := snapshot_find_semantic(&last_snap, "", a.stop_text, 0); stop_hit {
							break
						}
					}
				}
			}
			if len(last_filtered) > 0 {
				mirror_commit_ocr_nodes(sess, info, last_filtered, chrome)
			}
			trace_delivery("mirror_harvest_list")
			return true, ""
		}
		if info.kind == .Mock_Surface {
			if m := registry_find_mock(reg, sess.surface_id); m != nil {
				seen := make(map[string]bool, 32, context.temp_allocator)
				rows := mirror_harvest_extract_rows(m.nodes[:], false, context.temp_allocator)
				if harvested_out != nil {
					mirror_harvest_dedup_append(harvested_out, &seen, rows)
				}
			}
			return true, ""
		}
		return false, "harvest_list is supported on mirrored mobile surfaces"
	case Act_Patch_Text:
		mkind = .Fill
		if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
			if n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, a.occurrence); len(rerr) == 0 {
				target_node = n
				tx, ty = rect_center(n.bounds)
				trect = n.bounds
				mlabel = len(n.label) > 0 ? n.label : a.find_text
			}
		} else {
			mlabel = a.find_text
		}
	case Act_Swipe:
		mkind = .Swipe
		sa := a
		if info.kind == .Iphone_Mirror && sa.phone_coords {
			sa.x0, sa.y0 = iphone_mirror_map_phone_point(info, sa.x0, sa.y0)
			sa.x1, sa.y1 = iphone_mirror_map_phone_point(info, sa.x1, sa.y1)
			sa.phone_coords = false
			resolved_act = sa
		}
		scroll_atlas_advance(&sess.atlas, scroll_atlas_delta_from_swipe(sa.y0, sa.y1))
		tx, ty = sa.x1, sa.y1
	case Act_Drag:
		mkind = .Drag
		da := a
		vw := info.viewport_w > 1 ? info.viewport_w : f32(1280)
		vh := info.viewport_h > 1 ? info.viewport_h : f32(800)
		src_bounds: Rect
		if da.from_ref == 0 && spatial_anchor_active(da.spatial) {
			_, sx, sy, sbox, _, sok, serr := resolve_spatial_target(snap, info, da.from_role, da.from_name, 0, da.spatial)
			if !sok do return false, serr
			da.x0, da.y0 = sx, sy
			src_bounds = sbox
		} else if len(da.from_prompt) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
			if rx, ry, rok := reflex_sidecar_locate(info.window_id, info.pid, da.from_prompt); rok {
				da.x0, da.y0 = rx, ry
			} else {
				return false, "visual drag source not found (install Reflex in Settings > Computer use on Apple Silicon)"
			}
		} else if da.from_ref > 0 || len(da.from_name) > 0 || len(da.from_role) > 0 {
			n0, e0 := resolve_target_node(snap, da.from_ref, da.from_role, da.from_name, 0)
			if len(e0) > 0 {
				resolved_vis := false
				if da.from_ref == 0 && len(da.from_name) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
					if rx, ry, rok := reflex_sidecar_ocr_locate(info.window_id, info.pid, da.from_name); rok {
						da.x0, da.y0 = rx, ry
						resolved_vis = true
					} else if len(da.from_role) == 0 {
						if ax, ay, aok := reflex_sidecar_locate(info.window_id, info.pid, da.from_name); aok {
							da.x0, da.y0 = ax, ay
							resolved_vis = true
						}
					}
				}
				if !resolved_vis do return false, e0
			} else {
				src_bounds = n0.bounds
				cx, cy := rect_center(n0.bounds)
				ix := min(f32(4.0) / vw, n0.bounds.w * 0.25)
				iy := min(f32(4.0) / vh, n0.bounds.h * 0.25)
				switch strings.to_lower(strings.trim_space(da.from_edge), context.temp_allocator) {
				case "top":    da.x0, da.y0 = cx, n0.bounds.y + iy
				case "bottom": da.x0, da.y0 = cx, n0.bounds.y + n0.bounds.h - iy
				case "left":   da.x0, da.y0 = n0.bounds.x + ix, cy
				case "right":  da.x0, da.y0 = n0.bounds.x + n0.bounds.w - ix, cy
				case:          da.x0, da.y0 = cx, cy
				}
			}
		}
		if drag_dest_anchor_active(da.to_spatial) {
			dg := scene_graph_from_snapshot(snap, context.temp_allocator)
			land := scene_graph_drag_landing(&dg, da.to_spatial, src_bounds)
			if !land.ok {
				return false, fmt.tprintf("relational drag destination anchor not found")
			}
			da.x1, da.y1 = land.x, land.y
			trect = land.anchor_bounds
			mlabel = len(land.anchor_label) > 0 ? land.anchor_label : land.relation
		} else if len(da.to_prompt) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
			if rx, ry, rok := reflex_sidecar_locate(info.window_id, info.pid, da.to_prompt); rok {
				da.x1, da.y1 = rx, ry
				mlabel = da.to_prompt
			} else {
				return false, "visual drag destination not found (install Reflex in Settings > Computer use on Apple Silicon)"
			}
		} else if da.to_ref > 0 || len(da.to_name) > 0 || len(da.to_role) > 0 {
			n1, e1 := resolve_target_node(snap, da.to_ref, da.to_role, da.to_name, 0)
			if len(e1) > 0 {
				resolved_vis := false
				if da.to_ref == 0 && len(da.to_name) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
					if rx, ry, rok := reflex_sidecar_ocr_locate(info.window_id, info.pid, da.to_name); rok {
						da.x1, da.y1 = rx, ry
						mlabel = da.to_name
						resolved_vis = true
					} else if len(da.to_role) == 0 {
						if ax, ay, aok := reflex_sidecar_locate(info.window_id, info.pid, da.to_name); aok {
							da.x1, da.y1 = ax, ay
							mlabel = da.to_name
							resolved_vis = true
						}
					}
				}
				if !resolved_vis do return false, e1
			} else {
				da.x1, da.y1 = rect_center(n1.bounds)
				trect = n1.bounds
				mlabel = n1.label
			}
		} else if da.has_delta {
			da.x1 = clamp(da.x0 + da.dx / vw, f32(0.0), f32(1.0))
			da.y1 = clamp(da.y0 + da.dy / vh, f32(0.0), f32(1.0))
		}
		tx, ty = da.x1, da.y1
		resolved_act = da
	case Act_Key, Act_Menu:
		mkind = .Move
	case Act_Wait_Idle:
		if a.on_change && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
			limit := a.timeout_ms > 80 ? int(a.timeout_ms) : 5000
			if reflex_sidecar_ready_for_wait() {
				trig, ab, sup, _, _ := reflex_sidecar_watch(info.window_id, info.pid, "change", "", "", 0, 0, 1, 1, 0.015, limit)
				if sup {
					if ab do return false, "interrupted by user steer"
					if trig do return true, ""
					return false, fmt.tprintf("no visual change within %d ms", limit)
				}
			}
		}
		if len(a.prompt) > 0 && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) {
			limit := a.timeout_ms > 80 ? int(a.timeout_ms) : 5000
			if reflex_sidecar_ready_for_wait() {
				trig, ab, sup, _, _ := reflex_sidecar_watch(info.window_id, info.pid, "visual", "", a.prompt, 0, 0, 1, 1, 0.015, limit)
				if sup {
					if ab do return false, "interrupted by user steer"
					if trig do return true, ""
					return false, fmt.tprintf("visual target %q did not appear within %d ms", a.prompt, limit)
				}
			}
			return false, "visual watch requires Reflex (install in Settings > Computer use on Apple Silicon)"
		}
		if len(a.text) > 0 || len(a.not_text) > 0 {
			alts := len(a.text) > 0 ? strings.split(a.text, "|", context.temp_allocator) : nil
			not_alts := len(a.not_text) > 0 ? strings.split(a.not_text, "|", context.temp_allocator) : nil
			limit := a.timeout_ms > 80 ? int(a.timeout_ms) : 5000
			start := time.tick_now()
			wait_timeout_err :: proc(a: Act_Wait_Idle, limit: int) -> string {
				if len(a.text) > 0 && len(a.not_text) > 0 {
					return fmt.tprintf("%q did not appear while %q cleared within %d ms", a.text, a.not_text, limit)
				}
				if len(a.not_text) > 0 {
					return fmt.tprintf("%q remained visible after %d ms", a.not_text, limit)
				}
				return fmt.tprintf("%q did not appear within %d ms", a.text, limit)
			}
			if info.kind == .Iphone_Mirror {
				// Fast Vision OCR polling (~25-35ms) with <0.3ms pixel-delta fast-skip on unchanged
				// frames. Once matched, settle adaptively via frame_hash and commit directly.
				cx, cy, cw, ch, chrome := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
				last_hash: u64 = 0
				saw_change := false
				if a.after_change {
					init_hash := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
					if init_hash != 0 {
						changed, new_h := mirror_wait_frame_change(info.window_id, cx, cy, cw, ch, init_hash, 15, limit)
						if !changed {
							return false, fmt.tprintf("screen did not change within %d ms before waiting for %q", limit, len(a.text) > 0 ? a.text : a.not_text)
						}
						saw_change = true
						last_hash = new_h
					}
				}
				polls := 0
				use_reflex_wait := reflex_sidecar_ready_for_wait() && reflex_sidecar_session_open(info.window_id, info.pid, to_wait = true)
				use_reflex_ocr := use_reflex_wait
				// Speculative zero-token watch fast-path for clean single-target text_appear when Reflex is live.
				tried_watch := false
				for int(time.duration_milliseconds(time.tick_since(start))) < limit {
					if !use_reflex_wait {
						fh := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
						if polls > 0 && fh != 0 && fh == last_hash {
							time.sleep(12 * time.Millisecond)
							continue
						}
						last_hash = fh
					}
					polls += 1
					raw_ui: []Ui_Node
					got_reflex_nodes := false
					if use_reflex_ocr {
						// Prefer speculative dirty-tile `ocr_delta` (~0.2ms cache hit, ~10-28ms changed tiles)
						// with instant fallback to Fast Vision OCR if Reflex returns empty or errors.
						if rnodes, rok := reflex_sidecar_ocr_delta(info.window_id, info.pid, cx, cy, cw, ch, false, MAX_NODES, context.temp_allocator); rok && len(rnodes) > 0 {
							raw_ui = rnodes
							got_reflex_nodes = true
						} else {
							use_reflex_ocr = false
						}
					}
					ocr_buf := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
					ocr_cnt: i32 = 0
					if !got_reflex_nodes {
						ocr_cnt = cua_hal_capture_window_ocr_region_fast(info.window_id, 2200, 2000, cx, cy, cw, ch, &ocr_buf[0], MAX_NODES)
					}
					text_ok := len(alts) == 0
					not_text_ok := true
					if got_reflex_nodes {
						if !text_ok {
							text_ok = mirror_ui_nodes_match_any(raw_ui, alts, true)
						}
						if len(not_alts) > 0 {
							not_text_ok = !mirror_ui_nodes_match_any(raw_ui, not_alts, false)
						}
					} else {
						if !text_ok {
							text_ok = mirror_raw_nodes_match_any(ocr_buf[:ocr_cnt], alts, true)
						}
						if len(not_alts) > 0 {
							not_text_ok = !mirror_raw_nodes_match_any(ocr_buf[:ocr_cnt], not_alts, false)
						}
					}
					if text_ok && not_text_ok {
						// When the text appeared during an iOS UINavigationController push/pop
						// transition (polls > 1 or after_change), settle via 120 Hz Metal wait_stable
						// (or <0.3ms frame_hash fallback, capped at 110ms so animated video/story-ring
						// screens never burn extra latency beyond v5's 120ms). Skip redundant re-OCR
						// if the screen hash did not change during settle.
						if polls > 1 || saw_change {
							pre_settle_hash := last_hash
							_ = mirror_wait_frame_settle(info.window_id, cx, cy, cw, ch, 15, 110, info.pid)
							post_settle_hash := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
							need_reocr := pre_settle_hash == 0 || post_settle_hash == 0 || post_settle_hash != pre_settle_hash
							if need_reocr {
								if got_reflex_nodes {
									if snodes, sok := reflex_sidecar_ocr_delta(info.window_id, info.pid, cx, cy, cw, ch, false, MAX_NODES, context.temp_allocator); sok && len(snodes) > 0 {
										raw_ui = snodes
									}
								} else {
									settled_cnt := cua_hal_capture_window_ocr_region_fast(info.window_id, 2200, 2000, cx, cy, cw, ch, &ocr_buf[0], MAX_NODES)
									if settled_cnt > 0 do ocr_cnt = settled_cnt
								}
							}
						}
						if !got_reflex_nodes {
							raw_ui = raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator)
						}
						filtered := mirror_filter_soft_keyboard(raw_ui, context.temp_allocator)
						mirror_commit_ocr_nodes(sess, info, filtered, chrome)
						return true, ""
					}
					if use_reflex_wait {
						rem := limit - int(time.duration_milliseconds(time.tick_since(start)))
						if rem <= 0 do break
						if !tried_watch && len(a.text) > 0 && len(a.not_text) == 0 && !strings.contains(a.text, "|") {
							tried_watch = true
							trig, ab, sup, _, _ := reflex_sidecar_watch(info.window_id, info.pid, "text_appear", a.text, "", cx, cy, cw, ch, 0.015, min(rem, 1200))
							if sup {
								if ab do return false, "interrupted by user steer"
								if trig {
									_ = mirror_wait_frame_settle(info.window_id, cx, cy, cw, ch, 15, 220, info.pid)
									w_nodes: []Ui_Node
									if snodes, sok := reflex_sidecar_ocr_delta(info.window_id, info.pid, cx, cy, cw, ch, false, MAX_NODES, context.temp_allocator); sok && len(snodes) > 0 {
										w_nodes = snodes
									} else {
										wb := make([]Cua_Raw_Node, MAX_NODES, context.temp_allocator)
										wc := cua_hal_capture_window_ocr_region_fast(info.window_id, 2200, 2000, cx, cy, cw, ch, &wb[0], MAX_NODES)
										if wc > 0 do w_nodes = raw_nodes_to_ui(wb[:wc], context.temp_allocator)
									}
									filtered := mirror_filter_soft_keyboard(w_nodes, context.temp_allocator)
									mirror_commit_ocr_nodes(sess, info, filtered, chrome)
									return true, ""
								}
								continue
							}
						}
						_, _ = reflex_sidecar_wait_change(info.window_id, info.pid, cx, cy, cw, ch, 0.015, min(rem, 350))
					} else {
						time.sleep(25 * time.Millisecond)
					}
				}
				return false, wait_timeout_err(a, limit)
			}
			use_desk_reflex := info.kind == .Desktop_Window && len(a.not_text) == 0 && reflex_sidecar_ready_for_wait() && reflex_sidecar_session_open(info.window_id, info.pid, to_wait = true)
			if use_desk_reflex {
				trig, ab, sup, _, _ := reflex_sidecar_watch(info.window_id, info.pid, "text_appear", a.text, "", 0, 0, 1, 1, 0.012, limit)
				if sup {
					if ab do return false, "interrupted by user steer"
					if trig {
						_, _ = registry_observe(reg, sm, sess.surface_id, sess.agent_id, .Tree, MAX_NODES, context.temp_allocator)
						return true, ""
					}
					return false, wait_timeout_err(a, limit)
				}
			}
			// Snapshot initial full AXValue length of any focused/primary text field so desktop
			// wait(text) can also match full untruncated Terminal/editor scrollback tails (which
			// get truncated in the formatted tree preview) and never false-timeout after 25s!
			desk_ax_tail_matches :: proc(sess: ^Agent_Session, info: Surface_Info, alts: []string, not_alts: []string, baseline_len: int) -> (matched: bool, checked_ax: bool) {
				if info.kind != .Desktop_Window do return false, false
				snap_cur := session_curr_snapshot(sess)
				if snap_cur == nil do return false, false
				best_nid: u64 = 0
				for n in snap_cur.nodes {
					if n.role != .Text_Field || (.Ocr_Derived in n.flags) || n.native_id == 0 do continue
					if .Focused in n.flags {
						best_nid = n.native_id
						break
					}
					if best_nid == 0 do best_nid = n.native_id
				}
				if best_nid == 0 do return false, false
				val_buf := make([]u8, 65536, context.temp_allocator)
				g := coord_pid_lock(info.pid)
				got := cua_hal_ax_read_value(info.pid, best_nid, &val_buf[0], i32(len(val_buf)))
				coord_pid_unlock(g)
				if got <= 0 do return false, false
				full_s := string(val_buf[:got])
				// When baseline_len is set (after_change), match only newly appended delta tail so
				// echoed command strings before execution never false-fire!
				slice_s := (baseline_len > 0 && baseline_len < len(full_s)) ? full_s[baseline_len:] : full_s
				low_s := strings.to_lower(slice_s, context.temp_allocator)
				text_ok := len(alts) == 0
				if !text_ok {
					for alt in alts {
						w := strings.to_lower(strings.trim_space(alt), context.temp_allocator)
						if len(w) > 0 && strings.contains(low_s, w) {
							text_ok = true
							break
						}
					}
				}
				not_ok := true
				if len(not_alts) > 0 {
					for alt in not_alts {
						w := strings.to_lower(strings.trim_space(alt), context.temp_allocator)
						if len(w) > 0 && strings.contains(low_s, w) {
							not_ok = false
							break
						}
					}
				}
				return text_ok && not_ok, true
			}
			desk_baseline_len := 0
			if info.kind == .Desktop_Window && a.after_change {
				if snap_b := session_curr_snapshot(sess); snap_b != nil {
					for n in snap_b.nodes {
						if n.role == .Text_Field && !(.Ocr_Derived in n.flags) && n.native_id != 0 {
							val_b := make([]u8, 65536, context.temp_allocator)
							g := coord_pid_lock(info.pid)
							got_b := cua_hal_ax_read_value(info.pid, n.native_id, &val_b[0], i32(len(val_b)))
							coord_pid_unlock(g)
							if got_b > 0 { desk_baseline_len = int(got_b); break }
						}
					}
				}
			}
			for int(time.duration_milliseconds(time.tick_since(start))) < limit {
				txt, oerr := registry_observe(reg, sm, sess.surface_id, sess.agent_id, .Tree, MAX_NODES, context.temp_allocator)
				if len(oerr) == 0 {
					low_txt := strings.to_lower(txt, context.temp_allocator)
					text_ok := len(alts) == 0
					if !text_ok {
						for alt in alts {
							w := strings.to_lower(strings.trim_space(alt), context.temp_allocator)
							if len(w) > 0 && strings.contains(low_txt, w) {
								text_ok = true
								break
							}
						}
					}
					not_text_ok := true
					if len(not_alts) > 0 {
						for alt in not_alts {
							w := strings.to_lower(strings.trim_space(alt), context.temp_allocator)
							if len(w) > 0 && strings.contains(low_txt, w) {
								not_text_ok = false
								break
							}
						}
					}
					if text_ok && not_text_ok {
						return true, ""
					}
					// Also check full untruncated AXValue tail (e.g. Terminal.app scrollback >120 chars).
					if tail_ok, _ := desk_ax_tail_matches(sess, info, alts, not_alts, desk_baseline_len); tail_ok {
						return true, ""
					}
				}
				if use_desk_reflex {
					rem := limit - int(time.duration_milliseconds(time.tick_since(start)))
					if rem <= 0 do break
					_, _ = reflex_sidecar_wait_change(info.window_id, info.pid, 0, 0, 1, 1, 0.012, min(rem, 250))
				} else {
					time.sleep(60 * time.Millisecond)
				}
			}
			return false, wait_timeout_err(a, limit)
		}
		if a.stable && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) && reflex_sidecar_ready_for_wait() {
			qms := a.quiet_ms > 0 ? int(a.quiet_ms) : 70
			to := a.timeout_ms > 0 ? int(a.timeout_ms) : 2000
			if _, settled, sup := reflex_sidecar_wait_stable(info.window_id, info.pid, 0, 0, 1, 1, qms, 0.004, a.wait_motion_first, to); sup {
				return settled, settled ? "" : fmt.tprintf("window did not settle within %d ms", to)
			}
		}
		time.sleep(time.Duration(min(int(a.timeout_ms), 10_000)) * time.Millisecond)
		return true, ""
	case Act_Goto:
		scroll_atlas_reset(&sess.atlas)
		if info.kind == .Iphone_Mirror {
			u := strings.trim_space(a.url)
			if strings.equal_fold(u, "back") || strings.equal_fold(u, "home") ||
			   strings.has_prefix(u, "app:") || strings.has_prefix(u, "http://") || strings.has_prefix(u, "https://") {
				mkind = .Move
			} else {
				return false, "on iPhone Mirroring, goto supports \"back\", \"home\", \"app:<Name>\", or http(s):// URLs"
			}
		} else if info.kind != .Browser_Tab {
			return false, "goto works in browser tabs (or back/home/app:/url on iPhone Mirroring)"
		}
	case Act_Upload:
		if info.kind != .Browser_Tab && info.kind != .Desktop_Window && info.kind != .Mock_Surface do return false, "upload applies to browser tabs and desktop file dialogs"
	case Act_Dialog:
		if info.kind != .Browser_Tab && info.kind != .Mock_Surface do return false, "dialog applies to browser tabs"
	case Act_Rewind:
		if info.kind == .Mock_Surface do return true, ""
		if info.kind != .Desktop_Window && info.kind != .Iphone_Mirror {
			return false, "checkpoint/rewind applies to desktop windows and mirrored devices"
		}
		if len(a.save_checkpoint) > 0 {
			if reflex_sidecar_checkpoint(info.window_id, info.pid, a.save_checkpoint) {
				return true, ""
			}
			return false, "reflex sidecar unavailable for checkpoint"
		}
		if _, _, rok := reflex_sidecar_rewind(info.window_id, a.steps, a.to_checkpoint, a.verify_visual); rok {
			return true, ""
		}
		return false, "rewind failed (reflex sidecar unavailable or journal empty)"
	case Act_Mute:
		persist := a.has_persist ? a.persist : true
		ok_m, _, err_m := cua_audio_apply_mute(reg, sess.surface_id, a.muted, persist, context.temp_allocator)
		return ok_m, err_m
	case Act_Watch, Act_Stream:
		return true, ""
	case Act_Gesture:
		mkind = a.gesture == .Swipe ? .Swipe : .Scroll
		if a.ref == 0 && spatial_anchor_active(a.spatial) {
			n, sx, sy, sbox, slbl, sok, serr := resolve_spatial_target(snap, info, a.role, a.name, 0, a.spatial)
			if !sok do return false, serr
			target_node = n
			tx, ty = sx, sy
			trect = sbox
			mlabel = len(slbl) > 0 ? slbl : gesture_kind_str(a.gesture)
		} else if a.ref > 0 || len(a.role) > 0 || len(a.name) > 0 {
			n, rerr := resolve_target_node(snap, a.ref, a.role, a.name, 0)
			if len(rerr) > 0 do return false, rerr
			target_node = n
			tx, ty = rect_center(n.bounds)
			trect = n.bounds
			mlabel = len(n.label) > 0 ? n.label : gesture_kind_str(a.gesture)
		} else if a.has_xy {
			tx, ty = a.x, a.y
			mlabel = gesture_kind_str(a.gesture)
		} else {
			tx, ty = 0.5, 0.5
			mlabel = gesture_kind_str(a.gesture)
		}
	}

	// Pre-Action Act-Time Target Guard (`fast_path`: "shadow" | "guard").
	// Runs O(1) AX fingerprint or 64x64 micro-crop verification BEFORE recording motion
	// or injecting OS input. In "guard" mode, refuses cleanly on drift with structured reason.
	if fast_path != .Off && target_guard_action_needs_check(resolved_act) {
		gchk := target_guard_verify_before_act(reg, info, sess, snap, target_node, tx, ty, fast_path, context.temp_allocator)
		if guard_out != nil {
			guard_out.active = true
			guard_out.mode = fast_path
			if gchk.checked {
				guard_out.checks += 1
				guard_out.total_ms += gchk.elapsed_ms
				if gchk.passed {
					guard_out.passed_checks += 1
				} else if gchk.refused {
					guard_out.target_changed = true
				} else if gchk.shadow_drifted {
					guard_out.shadow_drifted = true
				}
				// Preserve first drift/refusal details if one already occurred in shadow mode,
				// otherwise always record the latest check.
				if gchk.refused || gchk.shadow_drifted || (!guard_out.target_changed && !guard_out.shadow_drifted) {
					guard_out.last = target_guard_clone_check(gchk, guard_alloc)
				}
			}
		}
		if gchk.refused {
			trace_delivery("target_guard_refused")
			return false, target_guard_format_error(&gchk, context.temp_allocator)
		}
	}

	ev := session_record_motion(sm, sess, mkind, tx, ty, trect, mlabel)
	recorder_note_motion(ev)
	emit_macos_overlay(sm, info, ev)

	// Optional inline confirmation pill anchored directly beside irreversible actions (Send/Delete/Pay).
	if click_a, is_click := resolved_act.(Act_Click); is_click && (info.kind == .Desktop_Window || info.kind == .Iphone_Mirror) && info.window_id != 0 {
		env_guard := os.get_env("DIRI_CUA_CONFIRM_IRREVERSIBLE", context.temp_allocator) == "1"
		need_confirm := click_a.confirm || (env_guard && is_irreversible_action_label(mlabel))
		if need_confirm && ODIN_OS == .Linux && !reg.mock_only {
			// Nothing here can ask on the spot, and going ahead would pass for a yes.
			lbl := len(mlabel) > 0 ? mlabel : "this click"
			if env_guard do return false, fmt.tprintf("%q needs the person's confirmation, which can't be shown on Linux: leave this click to them", lbl)
			return false, fmt.tprintf("confirmation can't be shown on Linux: ask the person in the chat about %q, then click without confirm", lbl)
		}
		if need_confirm && sm.overlay_on && cua_hal_overlay_loop_running() {
			lbl := len(mlabel) > 0 ? mlabel : "Confirm click"
			clbl := strings.clone_to_cstring(lbl, context.temp_allocator)
			dec := cua_hal_overlay_confirm_pill(
				ev.agent_slot, info.window_id,
				clamp(ev.to_x, 0, 1), clamp(ev.to_y, 0, 1),
				ev.target.x, ev.target.y, ev.target.w, ev.target.h,
				ev.rgba, clbl, 30_000,
			)
			if dec == 0 {
				return false, fmt.tprintf("cancelled by user before %q", lbl)
			}
			if dec < 0 && click_a.confirm {
				return false, fmt.tprintf("confirmation timed out before %q", lbl)
			}
		}
	}

	switch info.kind {
	case .Mock_Surface:
		return mock_exec_action(reg, sess.surface_id, resolved_act, target_node)

	case .Browser_Tab:
		trace_delivery("cdp")
		return cdp_exec_action(info.ws_url, &ev, resolved_act, target_node)

	case .Desktop_Window, .Iphone_Mirror:
		// Multi-Device Parallel Fleet Mode: do NOT hold `coord_pid_lock(info.pid)` across the
		// whole action (which would serialize multiple `mirror:<wid>` windows in Device Hub
		// during SkyLight capture, Vision OCR, frame-settle waits, or Reflex ANE RPCs).
		// Only the brief ~15-20ms HID/AX input injections inside `desktop_exec_action` acquire it.
		before := focus_frontmost()
		watch := cua_hal_focus_watch_begin(before, info.pid)
		ok_d, err_d, method, verified := desktop_exec_action(reg, info, snap, resolved_act, target_node, tx, ty)

		if len(method) > 0 do trace_delivery(method)
		trace_verified(verified)

		// Event-driven focus guard: 0ms overhead when nothing stole focus!
		taken, restored: bool
		cua_hal_focus_watch_end(watch, 550, &taken, &restored)
		if taken {
			tname := focus_native_app_name(info.pid, context.temp_allocator)
			pname := focus_native_app_name(before, context.temp_allocator)
			note := restored ? fmt.tprintf("%s came to the front during %s; %s was put back in front.", tname, action_name(act), pname) :
			                   fmt.tprintf("%s came to the front during %s and %s could not be put back in front.", tname, action_name(act), pname)
			session_note_focus(sess, note)
		}
		trace_focus(taken, restored)
		if ok_d && !verified && method == "wayland_pointer" do sess.unconfirmed_clicks += 1
		return ok_d, err_d

	case .Ios_Simulator:
		cudid := strings.clone_to_cstring(info.udid, context.temp_allocator)
		trace_delivery("sim_hid")
		sim_err :: proc(ok: bool) -> (bool, string) {
			if ok do return true, ""
			return false, "simulator input unavailable headlessly (install idb or open the simulator in Device Hub / Simulator.app)"
		}
		switch a in act {
		case Act_Click:
			return sim_err(cua_sim_tap(cudid, tx, ty))
		case Act_Fill:
			_ = cua_sim_tap(cudid, tx, ty)
			return sim_err(cua_sim_type_text(cudid, strings.clone_to_cstring(a.text, context.temp_allocator)))
		case Act_Clear:
			return sim_err(cua_sim_tap(cudid, tx, ty))
		case Act_Swipe:
			return sim_err(cua_sim_swipe(cudid, a.x0, a.y0, a.x1, a.y1, a.duration_ms))
		case Act_Drag:
			return sim_err(cua_sim_swipe(cudid, a.x0, a.y0, a.x1, a.y1, a.duration_ms))
		case Act_Scroll:
			y0: f32 = a.dy > 0 ? 0.72 : 0.28
			y1: f32 = a.dy > 0 ? 0.28 : 0.72
			return sim_err(cua_sim_swipe(cudid, 0.5, y0, 0.5, y1, 180))
		case Act_Key:
			return sim_err(cua_sim_type_text(cudid, strings.clone_to_cstring(a.key == "Enter" ? "\n" : a.key, context.temp_allocator)))
		case Act_Hover, Act_Select, Act_Scroll_To, Act_Scroll_To_Top, Act_Harvest_List, Act_Patch_Text, Act_Menu, Act_Wait_Idle, Act_Goto, Act_Upload, Act_Dialog, Act_Rewind, Act_Mute, Act_Watch, Act_Stream, Act_Gesture:
			return true, ""
		}

	case .Remote_Proxy:
		return false, "remote surface proxy not connected"
	}
	return false, "unsupported surface action"
}

MIRROR_LAYOUT_CACHE_CAP :: 16 // >= 8 concurrent mirrors/windows in Multi-Device Fleet Mode

Mirror_Layout_Entry :: struct {
	wid:            u32,
	vw, vh:         f32,
	cx, cy, cw, ch: f32,
	chrome_n:       int,
	chrome:         [6]Ui_Node,
	chrome_lbls:    [6][64]u8,
	cached_at:      time.Time,
}

@(private = "file")
g_mirror_layout_cache_mu: sync.Mutex

@(private = "file")
g_mirror_layout_cache: [MIRROR_LAYOUT_CACHE_CAP]Mirror_Layout_Entry

mirror_layout_cache_invalidate :: proc(wid: u32) {
	if wid == 0 do return
	sync.mutex_lock(&g_mirror_layout_cache_mu)
	defer sync.mutex_unlock(&g_mirror_layout_cache_mu)
	for i in 0 ..< len(g_mirror_layout_cache) {
		if g_mirror_layout_cache[i].wid == wid {
			g_mirror_layout_cache[i].wid = 0
		}
	}
}

mirror_layout_cache_clear :: proc() {
	sync.mutex_lock(&g_mirror_layout_cache_mu)
	defer sync.mutex_unlock(&g_mirror_layout_cache_mu)
	g_mirror_layout_cache = {}
}

@(private = "file")
mirror_layout_copy_chrome :: proc(e: ^Mirror_Layout_Entry, allocator := context.temp_allocator) -> []Ui_Node {
	if e.chrome_n <= 0 do return nil
	out := make([]Ui_Node, e.chrome_n, allocator)
	for i in 0 ..< e.chrome_n {
		out[i] = e.chrome[i]
		out[i].label = strings.clone(cstr_buf_to_string(e.chrome_lbls[i][:]), allocator)
	}
	return out
}

mirror_layout_cache_put :: proc(
	wid: u32,
	vw, vh: f32,
	cx, cy, cw, ch: f32,
	chrome: []Ui_Node = nil,
) {
	if wid == 0 do return
	now := time.now()
	sync.mutex_lock(&g_mirror_layout_cache_mu)
	defer sync.mutex_unlock(&g_mirror_layout_cache_mu)

	slot := -1
	for i in 0 ..< len(g_mirror_layout_cache) {
		if g_mirror_layout_cache[i].wid == wid {
			slot = i
			break
		}
	}
	if slot < 0 {
		slot = 0
		for i in 0 ..< len(g_mirror_layout_cache) {
			if g_mirror_layout_cache[i].wid == 0 {
				slot = i
				break
			}
			if time.diff(g_mirror_layout_cache[i].cached_at, g_mirror_layout_cache[slot].cached_at) > 0 {
				slot = i
			}
		}
	}
	e := &g_mirror_layout_cache[slot]
	e^ = {}
	e.wid = wid
	e.vw = vw
	e.vh = vh
	e.cx, e.cy, e.cw, e.ch = cx, cy, cw, ch
	e.cached_at = now
	e.chrome_n = min(len(chrome), len(e.chrome))
	for i in 0 ..< e.chrome_n {
		e.chrome[i] = chrome[i]
		e.chrome[i].label = ""
		s := utf8_truncate_bytes(chrome[i].label, len(e.chrome_lbls[i]) - 1)
		copy(e.chrome_lbls[i][:len(s)], s)
	}
}

mirror_layout_cache_get :: proc(
	wid: u32,
	vw, vh: f32,
	include_chrome := true,
	allocator := context.temp_allocator,
) -> (cx, cy, cw, ch: f32, chrome: []Ui_Node, ok: bool) {
	if wid == 0 do return 0, 0, 0, 0, nil, false
	now := time.now()
	sync.mutex_lock(&g_mirror_layout_cache_mu)
	defer sync.mutex_unlock(&g_mirror_layout_cache_mu)

	for i in 0 ..< len(g_mirror_layout_cache) {
		e := &g_mirror_layout_cache[i]
		if e.wid == wid {
			same_size := abs(e.vw - vw) < 2.0 && abs(e.vh - vh) < 2.0
			if !same_size do return 0, 0, 0, 0, nil, false
			ttl := e.cx > 0.05 ? 300 * time.Second : 60 * time.Second
			if time.diff(e.cached_at, now) < ttl {
				return e.cx, e.cy, e.cw, e.ch, include_chrome ? mirror_layout_copy_chrome(e, allocator) : nil, true
			}
			return 0, 0, 0, 0, nil, false
		}
	}
	return 0, 0, 0, 0, nil, false
}

// Resolves Device Hub / iPhone Mirroring canvas crop + chrome buttons with a thread-safe
// geometry-keyed cache so concurrent multi-device mirrors skip the 40-120ms synchronous AX
// walk AND never leak Device Hub's sidebar into OCR on a transient AX timeout.
iphone_mirror_resolve_layout :: proc(
	info: Surface_Info,
	mode: Observe_Mode,
	allocator := context.temp_allocator,
) -> (crop_x, crop_y, crop_w, crop_h: f32, chrome: []Ui_Node) {
	now := time.now()
	has_stale := false
	stale_entry: Mirror_Layout_Entry
	{
		sync.mutex_lock(&g_mirror_layout_cache_mu)
		for i in 0 ..< len(g_mirror_layout_cache) {
			e := &g_mirror_layout_cache[i]
			if e.wid == info.window_id && e.wid != 0 {
				same_size := abs(e.vw - info.viewport_w) < 2.0 && abs(e.vh - info.viewport_h) < 2.0
				if same_size {
					// Keep a verified sidebar-cropped layout sticky for 5 minutes while window
					// geometry stays unchanged so transient/partial AX walks on mostly-white iOS
					// screens never leak Device Hub's left sidebar into OCR.
					ttl := e.cx > 0.05 ? 300 * time.Second : 60 * time.Second
					if time.diff(e.cached_at, now) < ttl {
						out_cx, out_cy, out_cw, out_ch := e.cx, e.cy, e.cw, e.ch
						out_chrome := mode == .Vision ? nil : mirror_layout_copy_chrome(e, allocator)
						sync.mutex_unlock(&g_mirror_layout_cache_mu)
						return out_cx, out_cy, out_cw, out_ch, out_chrome
					}
					has_stale = true
					stale_entry = e^
				}
				break
			}
		}
		sync.mutex_unlock(&g_mirror_layout_cache_mu)
	}

	// AX tree walk runs lock-free per window_id so concurrent Device Hub mirrors never block each other.
	ax_nodes: []Ui_Node
	if mode != .Vision {
		ax_buf := make([]Cua_Raw_Node, 128, context.temp_allocator)
		ax_cnt := cua_hal_read_ax_tree(info.pid, info.window_id, &ax_buf[0], i32(len(ax_buf)), 10, 120)
		if ax_cnt > 0 {
			ax_nodes = raw_nodes_to_ui(ax_buf[:ax_cnt], context.temp_allocator)
		}
	}

	// If AX timed out or returned empty, reuse the last known geometry-matched crop & chrome
	// instead of falling back to full-window OCR (which would leak Device Hub's sidebar).
	if len(ax_nodes) == 0 && mode != .Vision {
		if has_stale {
			out_chrome := mirror_layout_copy_chrome(&stale_entry, allocator)
			mirror_layout_cache_put(info.window_id, info.viewport_w, info.viewport_h, stale_entry.cx, stale_entry.cy, stale_entry.cw, stale_entry.ch, out_chrome)
			return stale_entry.cx, stale_entry.cy, stale_entry.cw, stale_entry.ch, out_chrome
		}
		if strings.equal_fold(info.app_or_url, "Device Hub") && info.viewport_w > info.viewport_h * 0.85 {
			// Conservative fallback crop when Device Hub has its sidebar open and cold AX failed.
			return 0.225, 0.062, 0.775, 0.883, nil
		}
	}

	cx, cy, cw, ch, kept := iphone_mirror_canvas_and_chrome(info.app_or_url, ax_nodes, allocator)
	// Never downgrade a previously valid sidebar-cropped Device Hub layout to full-window on a
	// partial AX refresh, and enforce the conservative sidebar crop on wide Device Hub windows.
	if strings.equal_fold(info.app_or_url, "Device Hub") && info.viewport_w > info.viewport_h * 0.85 && cx < 0.05 && cw > 0.95 {
		if has_stale && stale_entry.cx > 0.05 {
			out_chrome := mode == .Vision ? nil : mirror_layout_copy_chrome(&stale_entry, allocator)
			mirror_layout_cache_put(info.window_id, info.viewport_w, info.viewport_h, stale_entry.cx, stale_entry.cy, stale_entry.cw, stale_entry.ch, out_chrome)
			return stale_entry.cx, stale_entry.cy, stale_entry.cw, stale_entry.ch, out_chrome
		}
		cx, cy, cw, ch = 0.225, 0.062, 0.775, 0.883
	}
	if len(ax_nodes) > 0 && info.window_id != 0 {
		mirror_layout_cache_put(info.window_id, info.viewport_w, info.viewport_h, cx, cy, cw, ch, kept)
	}
	return cx, cy, cw, ch, kept
}

// 6ms ANE semantic grounding fallback for unlabeled iOS controls ("share icon", "blue send arrow",
// "heart button", "search magnifying glass", or `|`-separated alternatives) scoped to the mirrored
// phone bezel so Device Hub's sidebar never steals a match. Zero app-specific heuristics.
mirror_reflex_ground_control :: proc(info: Surface_Info, query: string) -> (x: f32, y: f32, box: Rect, ok: bool) {
	if info.kind != .Iphone_Mirror || info.window_id == 0 do return 0, 0, {}, false
	q := strings.trim_space(query)
	if len(q) == 0 || !reflex_sidecar_daemon_listening() do return 0, 0, {}, false

	cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
	raw_parts := strings.split(q, "|", context.temp_allocator)
	prompts := make([dynamic]string, 0, len(raw_parts), context.temp_allocator)
	for p in raw_parts {
		tp := strings.trim_space(p)
		if len(tp) > 0 do append(&prompts, tp)
	}
	if len(prompts) == 0 do return 0, 0, {}, false

	if len(prompts) > 1 {
		if hits, hok := reflex_sidecar_ane_locate_batch(info.window_id, info.pid, prompts[:], cx, cy, cw, ch, context.temp_allocator); hok && len(hits) > 0 {
			best_idx := -1
			for h, i in hits {
				if h.x < 0 || h.x > 1 || h.y < 0 || h.y > 1 do continue
				if best_idx < 0 || h.confidence > hits[best_idx].confidence ||
				   (h.confidence == hits[best_idx].confidence && h.margin > hits[best_idx].margin) {
					best_idx = i
				}
			}
			if best_idx >= 0 {
				return hits[best_idx].x, hits[best_idx].y, {}, true
			}
		}
	}

	if rx, ry, rbox, rok := reflex_sidecar_locate_box(info.window_id, info.pid, prompts[0], "dark empty background", true, true, cx, cy, cw, ch); rok {
		if rx >= cx - 0.02 && rx <= cx + cw + 0.02 && ry >= cy - 0.02 && ry <= cy + ch + 0.02 {
			return rx, ry, rbox, true
		}
	}
	if hits, hok := reflex_sidecar_ane_locate_batch(info.window_id, info.pid, prompts[:1], cx, cy, cw, ch, context.temp_allocator); hok && len(hits) > 0 {
		h := hits[0]
		if h.x >= 0 && h.x <= 1 && h.y >= 0 && h.y <= 1 {
			return h.x, h.y, {}, true
		}
	}
	return 0, 0, {}, false
}

// Strips iOS on-screen QWERTY soft-keyboard keycaps when visible in the bottom ~38% of a
// mirrored iPhone frame (>=10 single-letter OCR boxes in y >= 0.62) so snapshots stay clean
// and semantic clicks never accidentally hit a keyboard key.
mirror_filter_soft_keyboard :: proc(nodes: []Ui_Node, allocator := context.temp_allocator) -> []Ui_Node {
	if len(nodes) < 12 do return nodes
	single_cnt := 0
	kb_top: f32 = 1.0
	for n in nodes {
		if !(.Ocr_Derived in n.flags) || n.role == .Text_Field do continue
		if n.bounds.y < 0.62 do continue
		lbl := strings.trim_space(n.label)
		if len(lbl) == 1 && ((lbl[0] >= 'a' && lbl[0] <= 'z') || (lbl[0] >= 'A' && lbl[0] <= 'Z')) {
			single_cnt += 1
			if n.bounds.y < kb_top do kb_top = n.bounds.y
		}
	}
	if single_cnt < 10 do return nodes
	cutoff := kb_top - 0.015
	out := make([dynamic]Ui_Node, 0, len(nodes), allocator)
	for n in nodes {
		if (.Ocr_Derived in n.flags) && n.role != .Text_Field && n.bounds.y >= cutoff {
			continue
		}
		append(&out, n)
	}
	return out[:]
}

mirror_scroll_to_dy :: proc(direction: string) -> f32 {
	if strings.equal_fold(strings.trim_space(direction), "up") do return -420
	return 420
}

mirror_wait_frame_settle :: proc(window_id: u32, cx, cy, cw, ch: f32, poll_ms := 15, cap_ms := 220, pid: i32 = 0) -> bool {
	if window_id == 0 do return false
	// 120 Hz Metal GPU motion-energy settle when `diri-reflex` is listening;
	// instant fallback to <0.3ms `cua_hal_window_frame_hash` when Reflex isn't running.
	if reflex_sidecar_daemon_listening() {
		qms := clamp(max(poll_ms * 3, 45), 15, 250)
		to := max(cap_ms, 80)
		if _, settled, sup := reflex_sidecar_wait_stable(window_id, pid, cx, cy, cw, ch, qms, 0.004, false, to); sup {
			return settled
		}
	}
	prev := cua_hal_window_frame_hash(window_id, cx, cy, cw, ch)
	if prev == 0 {
		time.sleep(time.Duration(min(cap_ms, 120)) * time.Millisecond)
		return false
	}
	t0 := time.tick_now()
	for int(time.duration_milliseconds(time.tick_since(t0))) < cap_ms {
		time.sleep(time.Duration(max(5, poll_ms)) * time.Millisecond)
		h := cua_hal_window_frame_hash(window_id, cx, cy, cw, ch)
		if h != 0 && h == prev do return true
		if h != 0 do prev = h
	}
	return false
}

// Computes the surface ROI and current <0.3ms frame hash for fallback stuck detection.
surface_frame_roi_and_hash :: proc(info: Surface_Info) -> (cx, cy, cw, ch: f32, hash: u64) {
	if info.window_id == 0 do return 0, 0, 1, 1, 0
	if info.kind == .Iphone_Mirror {
		cx, cy, cw, ch, _ = iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
	} else {
		cx, cy, cw, ch = 0, 0, 1, 1
	}
	hash = cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
	return cx, cy, cw, ch, hash
}

mirror_wait_frame_change :: proc(window_id: u32, cx, cy, cw, ch: f32, prev_hash: u64, poll_ms := 15, cap_ms := 120) -> (changed: bool, new_hash: u64) {
	if window_id == 0 || prev_hash == 0 do return false, prev_hash
	t0 := time.tick_now()
	for int(time.duration_milliseconds(time.tick_since(t0))) < cap_ms {
		time.sleep(time.Duration(max(5, poll_ms)) * time.Millisecond)
		h := cua_hal_window_frame_hash(window_id, cx, cy, cw, ch)
		if h != 0 && h != prev_hash do return true, h
	}
	return false, prev_hash
}

MIRROR_SPOTLIGHT_POLL_MS         :: 15
MIRROR_SPOTLIGHT_APPEAR_CAP_MS   :: 550
MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS :: 120
MIRROR_SPOTLIGHT_FALLBACK_MS     :: 450

Mirror_Spotlight_Wait_Result :: enum u8 {
	Fallback_No_Hash,
	Appeared_And_Settled,
	Timed_Out,
}

// Pure, testable timing/state-transition helper for iOS Spotlight cold-open settle:
//   - If `pre_hash == 0`, falls back to a fixed `fallback_ms` (450ms) wait.
//   - Otherwise polls `sample_hash` every `poll_ms` (15ms) up to `appear_cap_ms` (550ms)
//     until `frame_hash != pre_hash`, then settles the slide-down animation and waits
//     `focus_settle_ms` (120ms) so Spotlight's search field is first responder before typing.
mirror_wait_spotlight_ready_with :: proc(
	pre_hash: u64,
	poll_ms: int,
	appear_cap_ms: int,
	focus_settle_ms: int,
	fallback_ms: int,
	user_data: rawptr,
	sample_hash: proc(user_data: rawptr) -> u64,
	wait_settle: proc(user_data: rawptr) -> bool,
	sleep_ms: proc(ms: int, user_data: rawptr),
) -> (result: Mirror_Spotlight_Wait_Result, waited_ms: int, polls: int) {
	if pre_hash == 0 {
		if fallback_ms > 0 && sleep_ms != nil do sleep_ms(fallback_ms, user_data)
		return .Fallback_No_Hash, max(0, fallback_ms), 0
	}
	step := max(5, poll_ms)
	elapsed := 0
	for elapsed < appear_cap_ms {
		if sleep_ms != nil do sleep_ms(step, user_data)
		elapsed += step
		polls += 1
		h := sample_hash != nil ? sample_hash(user_data) : 0
		if h != 0 && h != pre_hash {
			if wait_settle != nil {
				_ = wait_settle(user_data)
			}
			if focus_settle_ms > 0 && sleep_ms != nil {
				sleep_ms(focus_settle_ms, user_data)
				elapsed += focus_settle_ms
			}
			return .Appeared_And_Settled, elapsed, polls
		}
	}
	return .Timed_Out, elapsed, polls
}

mirror_wait_spotlight_ready :: proc(window_id: u32, cx, cy, cw, ch: f32, pre_hash: u64, pid: i32 = 0) -> Mirror_Spotlight_Wait_Result {
	Ctx :: struct {
		window_id:      u32,
		cx, cy, cw, ch: f32,
		pid:            i32,
	}
	ctx := Ctx{window_id = window_id, cx = cx, cy = cy, cw = cw, ch = ch, pid = pid}
	res, _, _ := mirror_wait_spotlight_ready_with(
		pre_hash,
		MIRROR_SPOTLIGHT_POLL_MS,
		MIRROR_SPOTLIGHT_APPEAR_CAP_MS,
		MIRROR_SPOTLIGHT_FOCUS_SETTLE_MS,
		MIRROR_SPOTLIGHT_FALLBACK_MS,
		&ctx,
		proc(ud: rawptr) -> u64 {
			c := (^Ctx)(ud)
			if c.window_id == 0 do return 0
			return cua_hal_window_frame_hash(c.window_id, c.cx, c.cy, c.cw, c.ch)
		},
		proc(ud: rawptr) -> bool {
			c := (^Ctx)(ud)
			if c.window_id == 0 do return false
			return mirror_wait_frame_settle(c.window_id, c.cx, c.cy, c.cw, c.ch, MIRROR_SPOTLIGHT_POLL_MS, 180, c.pid)
		},
		proc(ms: int, _: rawptr) {
			if ms > 0 do time.sleep(time.Duration(ms) * time.Millisecond)
		},
	)
	return res
}

MIRROR_BACK_CHANGE_POLL_MS :: 15
MIRROR_BACK_CHANGE_CAP_MS  :: 180
MIRROR_BACK_RETRY_DELAY_MS :: 120

Mirror_Back_Retry_Result :: struct {
	ok:        bool,
	changed:   bool,
	retried:   bool,
	attempts:  int,
	waited_ms: int,
}

// Pure, testable retry guard for iOS `back` under `expect_change: true`:
// iOS `UINavigationController` pop-lock races can swallow a back tap fired right after an
// animation. When `expect_change` is enabled and `pre_hash != 0`, check whether the frame
// hash changed; if unchanged, wait `retry_delay_ms` (~120ms), verify the frame is still
// unchanged (avoiding a double-pop on a slow transition), then retry once and re-check.
mirror_exec_back_with_expect_change :: proc(
	expect_change: bool,
	pre_hash: u64,
	retry_delay_ms: int,
	user_data: rawptr,
	send_back: proc(user_data: rawptr) -> bool,
	wait_change: proc(pre_hash: u64, user_data: rawptr) -> bool,
	sample_hash: proc(user_data: rawptr) -> u64,
	sleep_ms: proc(ms: int, user_data: rawptr),
) -> Mirror_Back_Retry_Result {
	res: Mirror_Back_Retry_Result
	if send_back == nil do return res
	res.attempts = 1
	if !send_back(user_data) {
		return res
	}
	res.ok = true
	if !expect_change || pre_hash == 0 {
		return res
	}
	if wait_change != nil && wait_change(pre_hash, user_data) {
		res.changed = true
		return res
	}
	if retry_delay_ms > 0 && sleep_ms != nil {
		sleep_ms(retry_delay_ms, user_data)
		res.waited_ms += retry_delay_ms
	}
	if sample_hash != nil {
		if h := sample_hash(user_data); h != 0 && h != pre_hash {
			res.changed = true
			return res
		}
	}
	res.retried = true
	res.attempts = 2
	if !send_back(user_data) {
		res.ok = false
		return res
	}
	if wait_change != nil && wait_change(pre_hash, user_data) {
		res.changed = true
	}
	return res
}

mirror_is_synthetic_control_label :: proc(label: string) -> bool {
	s := strings.to_lower(strings.trim_space(label), context.temp_allocator)
	if len(s) == 0 do return false
	switch s {
	case "composer", "send", "top-left icon", "top-right icon", "sheet grabber", "close modal",
	     "home", "rotate left", "app switcher", "spotlight":
		return true
	}
	return strings.has_prefix(s, "tab-bar icon ") || strings.has_prefix(s, "rail icon ")
}

mirror_is_composer_placeholder :: proc(label: string) -> bool {
	s := strings.trim_space(label)
	for len(s) > 0 {
		if s[len(s) - 1] == '.' || s[len(s) - 1] == ' ' {
			s = s[:len(s) - 1]
			continue
		}
		// Strip trailing UTF-8 ellipsis "…" (E2 80 A6)
		if len(s) >= 3 && s[len(s) - 3] == 0xE2 && s[len(s) - 2] == 0x80 && s[len(s) - 1] == 0xA6 {
			s = s[:len(s) - 3]
			continue
		}
		break
	}
	low := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	if len(low) == 0 do return true
	switch low {
	case "mensaje", "message", "send a message", "enviar un mensaje", "envía un mensaje", "envia un mensaje",
	     "escribe un mensaje", "escribir un mensaje", "write a message", "type a message",
	     "add comment", "add a comment", "añadir comentario", "añadir un comentario",
	     "agrega un comentario", "agregar un comentario", "comentar", "comment",
	     "reply", "responder", "say hi", "say something", "di algo", "di hola",
	     "text message", "imessage", "search", "buscar":
		return true
	}
	return false
}

// Returns true ONLY when the targeted mirror composer is empty or overlaps exclusively
// known placeholder text (zero non-placeholder draft text inside its bounds).
mirror_composer_is_empty :: proc(snap: ^Ui_Snapshot, target_node: ^Ui_Node) -> bool {
	if target_node == nil do return false
	if len(strings.trim_space(target_node.value)) > 0 && !mirror_is_composer_placeholder(target_node.value) {
		return false
	}
	is_visual_composer := target_node.role == .Text_Field || strings.equal_fold(strings.trim_space(target_node.label), "Composer")
	is_placeholder_target := mirror_is_composer_placeholder(target_node.label)
	if !is_visual_composer && !is_placeholder_target do return false

	box := target_node.bounds
	if !is_visual_composer && snap != nil && box.w > 0 && box.h > 0 {
		for n in snap.nodes {
			if n.role != .Text_Field && !strings.equal_fold(strings.trim_space(n.label), "Composer") do continue
			if n.bounds.w <= 0 || n.bounds.h <= 0 do continue
			if box.x + box.w > n.bounds.x && box.x < n.bounds.x + n.bounds.w &&
			   box.y + box.h > n.bounds.y && box.y < n.bounds.y + n.bounds.h {
				box = n.bounds
				break
			}
		}
	}
	if snap != nil && box.w > 0 && box.h > 0 {
		for n in snap.nodes {
			if n.bounds == target_node.bounds && n.label == target_node.label do continue
			if !(.Ocr_Derived in n.flags) do continue
			if n.role == .Text_Field || mirror_is_synthetic_control_label(n.label) do continue
			nx := n.bounds.x + n.bounds.w * 0.5
			ny := n.bounds.y + n.bounds.h * 0.5
			if nx >= box.x - 0.01 && nx <= box.x + box.w + 0.01 &&
			   ny >= box.y - 0.008 && ny <= box.y + box.h + 0.008 {
				if !mirror_is_composer_placeholder(n.label) {
					return false
				}
			}
		}
	}
	return true
}

@(private = "file")
mirror_label_matches_alts :: proc(label: string, alts: []string, use_confusable: bool) -> bool {
	if len(label) == 0 || len(alts) == 0 do return false
	low_lbl := strings.to_lower(label, context.temp_allocator)
	for alt in alts {
		w := strings.to_lower(strings.trim_space(alt), context.temp_allocator)
		if len(w) > 0 && strings.contains(low_lbl, w) do return true
	}
	if use_confusable {
		for alt in alts {
			if ok, _ := ocr_confusable_matches(label, alt); ok do return true
		}
	}
	return false
}

mirror_ui_nodes_match_any :: proc(nodes: []Ui_Node, alts: []string, use_confusable: bool) -> bool {
	for nd in nodes {
		if mirror_label_matches_alts(nd.label, alts, use_confusable && (.Ocr_Derived in nd.flags)) do return true
	}
	return false
}

@(private = "file")
mirror_raw_nodes_match_any :: proc(nodes: []Cua_Raw_Node, alts: []string, use_confusable: bool) -> bool {
	for &nd in nodes {
		lbl := cstr_buf_to_string(nd.label[:])
		is_ocr := (nd.flags & u16(1 << 6)) != 0
		if mirror_label_matches_alts(lbl, alts, use_confusable && is_ocr) do return true
	}
	return false
}

// Groups visible OCR nodes into reading-order horizontal rows (e.g. "@handle | Seguir")
// while stripping status-bar chrome and synthetic CV control labels.
mirror_harvest_extract_rows :: proc(nodes: []Ui_Node, is_mirror := true, allocator := context.temp_allocator) -> []string {
	cands := make([dynamic]Ui_Node, 0, len(nodes), context.temp_allocator)
	for n in nodes {
		lbl := strings.trim_space(n.label)
		if len(lbl) == 0 do continue
		if is_mirror {
			if !(.Ocr_Derived in n.flags) do continue
			if mirror_is_synthetic_control_label(lbl) do continue
			if n.bounds.y < 0.08 && len(lbl) <= 10 do continue
		}
		c := n
		c.label = lbl
		append(&cands, c)
	}
	if len(cands) == 0 do return nil

	slice.sort_by(cands[:], proc(a, b: Ui_Node) -> bool {
		ya := a.bounds.y + a.bounds.h * 0.5
		yb := b.bounds.y + b.bounds.h * 0.5
		band := max(f32(0.012), min(a.bounds.h, b.bounds.h) * 0.65)
		if abs(ya - yb) > band do return ya < yb
		return a.bounds.x < b.bounds.x
	})

	rows := make([dynamic]string, 0, len(cands), allocator)
	i := 0
	for i < len(cands) {
		row_y := cands[i].bounds.y + cands[i].bounds.h * 0.5
		row_h := cands[i].bounds.h
		j := i + 1
		for j < len(cands) {
			ny := cands[j].bounds.y + cands[j].bounds.h * 0.5
			band := max(f32(0.012), min(row_h, cands[j].bounds.h) * 0.65)
			if abs(ny - row_y) > band do break
			j += 1
		}
		if j == i + 1 {
			append(&rows, strings.clone(cands[i].label, allocator))
		} else {
			// Sort tokens on the same horizontal row left-to-right.
			slice.sort_by(cands[i:j], proc(a, b: Ui_Node) -> bool {
				return a.bounds.x < b.bounds.x
			})
			sb := strings.builder_make(allocator)
			for k := i; k < j; k += 1 {
				if k > i do strings.write_string(&sb, " | ")
				strings.write_string(&sb, cands[k].label)
			}
			append(&rows, strings.to_string(sb))
		}
		i = j
	}
	return rows[:]
}

mirror_harvest_dedup_append :: proc(out: ^[dynamic]string, seen: ^map[string]bool, rows: []string) {
	for r in rows {
		trimmed := strings.trim_space(r)
		if len(trimmed) == 0 do continue
		key := strings.to_lower(trimmed, context.temp_allocator)
		if key in seen^ do continue
		seen^[strings.clone(key, seen.allocator)] = true
		append(out, strings.clone(trimmed, out.allocator))
	}
}

@(private = "file")
mirror_commit_ocr_nodes :: proc(sess: ^Agent_Session, info: Surface_Info, ocr_nodes: []Ui_Node, chrome: []Ui_Node) {
	if len(chrome) > 0 {
		merged := make([dynamic]Ui_Node, 0, min(len(ocr_nodes) + len(chrome), MAX_NODES), context.temp_allocator)
		for n in ocr_nodes do append(&merged, n)
		for n in chrome {
			if len(merged) >= MAX_NODES do break
			append(&merged, n)
		}
		_, _ = session_commit_snapshot(sess, info.kind, info.title, info.app_or_url, merged[:], MAX_NODES, window_id = info.window_id)
	} else {
		_, _ = session_commit_snapshot(sess, info.kind, info.title, info.app_or_url, ocr_nodes, MAX_NODES, window_id = info.window_id)
	}
}

// Maps phone-relative 0..1 coordinates (px, py) into full Device Hub / iPhone Mirroring window
// coordinates using the cached tight phone bezel rect so unlabeled icon taps survive zoom & resize.
iphone_mirror_map_phone_point :: proc(info: Surface_Info, px, py: f32) -> (wx, wy: f32) {
	rx, ry, rw, rh: f32
	if !cua_hal_get_mirror_phone_rect(info.window_id, &rx, &ry, &rw, &rh) {
		cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
		rx, ry, rw, rh = cx, cy, cw, ch
	}
	return clamp(rx + clamp(px, f32(0.0), f32(1.0)) * rw, f32(0.01), f32(0.99)),
	       clamp(ry + clamp(py, f32(0.0), f32(1.0)) * rh, f32(0.01), f32(0.99))
}

// Extracts the mirrored phone canvas crop rectangle (stripping Device Hub's sidebar and
// toolbars so Vision OCR runs ~2-3x faster with zero sidebar noise) and preserves essential
// hardware controls (Home, Rotate Left, App Switcher, Spotlight) with live AX tokens.
iphone_mirror_canvas_and_chrome :: proc(
	app_name: string,
	ax_nodes: []Ui_Node,
	allocator := context.temp_allocator,
) -> (crop_x, crop_y, crop_w, crop_h: f32, chrome: []Ui_Node) {
	is_device_hub := strings.equal_fold(app_name, "Device Hub")
	x0: f32 = 0.0
	y0: f32 = is_device_hub ? 0.062 : 0.035
	x1: f32 = 1.0
	y1: f32 = is_device_hub ? 0.945 : 1.0

	kept := make([dynamic]Ui_Node, 0, 6, allocator)
	has_label :: proc(list: []Ui_Node, lbl: string) -> bool {
		for n in list {
			if strings.equal_fold(n.label, lbl) do return true
		}
		return false
	}

	for n in ax_nodes {
		if is_device_hub {
			if n.role == .Table && strings.equal_fold(n.label, "Sidebar") && n.bounds.x < 0.06 && n.bounds.w > 0.08 && n.bounds.w < 0.45 {
				x0 = max(x0, min(n.bounds.x + n.bounds.w + 0.006, f32(0.46)))
			}
			if n.bounds.y < 0.09 && n.bounds.h > 0.005 {
				if strings.equal_fold(n.label, "Hide Sidebar") || strings.equal_fold(n.label, "Show Sidebar") ||
				   strings.equal_fold(n.label, "Capture Keyboard") || strings.equal_fold(n.label, "Zoom In") {
					y0 = max(y0, min(n.bounds.y + n.bounds.h + 0.005, f32(0.14)))
				}
			}
			if n.bounds.y > 0.84 && (strings.equal_fold(n.label, "Home") || strings.equal_fold(n.label, "Screenshot") || strings.equal_fold(n.label, "Rotate Left")) {
				y1 = min(y1, max(n.bounds.y - 0.006, f32(0.80)))
			}
		}

		if n.role == .Button && n.native_id > 0 {
			if strings.equal_fold(n.label, "Home") ||
			   strings.equal_fold(n.label, "Rotate Left") ||
			   strings.equal_fold(n.label, "App Switcher") ||
			   strings.equal_fold(n.label, "Spotlight") {
				if !has_label(kept[:], n.label) {
					append(&kept, n)
				}
			}
		}
	}

	if x1 - x0 < 0.25 {
		x0 = 0.0
		x1 = 1.0
	}
	if y1 - y0 < 0.40 {
		y0 = 0.0
		y1 = 1.0
	}
	return x0, y0, x1 - x0, y1 - y0, kept[:]
}

// Translates a scroll(dx, dy) on iPhone Mirroring / Device Hub into a natural touch swipe
// anchored inside the mirrored phone viewport (positive dy = scroll content down = drag up).
iphone_mirror_scroll_coords :: proc(
	snap: ^Ui_Snapshot,
	app_name: string,
	target_node: ^Ui_Node,
	tx, ty, dx, dy: f32,
) -> (x0, y0, x1, y1: f32) {
	phone_cx: f32 = strings.equal_fold(app_name, "Device Hub") ? 0.61 : 0.50
	phone_cy: f32 = 0.50
	if target_node != nil && target_node.bounds.w > 0 && target_node.bounds.h > 0 {
		phone_cx = clamp(tx, f32(0.15), f32(0.90))
		phone_cy = clamp(ty, f32(0.25), f32(0.75))
	} else if snap != nil {
		min_x: f32 = 1.0
		max_x: f32 = 0.0
		ocr_n := 0
		for n in snap.nodes {
			if !(.Ocr_Derived in n.flags) do continue
			if n.bounds.w <= 0 || n.bounds.h <= 0 do continue
			min_x = min(min_x, n.bounds.x)
			max_x = max(max_x, n.bounds.x + n.bounds.w)
			ocr_n += 1
		}
		if ocr_n >= 2 && max_x > min_x {
			phone_cx = clamp((min_x + max_x) * 0.5, f32(0.25), f32(0.85))
		}
	}

	if abs(dx) > abs(dy) {
		span := clamp(abs(dx) / 1000.0, f32(0.14), f32(0.32))
		half := span * 0.5
		if dx > 0 {
			return clamp(phone_cx + half, f32(0.10), f32(0.92)), phone_cy, clamp(phone_cx - half, f32(0.10), f32(0.92)), phone_cy
		}
		return clamp(phone_cx - half, f32(0.10), f32(0.92)), phone_cy, clamp(phone_cx + half, f32(0.10), f32(0.92)), phone_cy
	}

	span := clamp(abs(dy) / 1000.0, f32(0.20), f32(0.46))
	half := span * 0.5
	if dy >= 0 {
		return phone_cx, clamp(phone_cy + half, f32(0.18), f32(0.84)), phone_cx, clamp(phone_cy - half, f32(0.14), f32(0.82))
	}
	return phone_cx, clamp(phone_cy - half, f32(0.14), f32(0.82)), phone_cx, clamp(phone_cy + half, f32(0.18), f32(0.84))
}

// Computes full-page dead-stop swipe coordinates anchored inside the mirrored phone viewport (cx, cy, cw, ch)
// so `harvest_list` advances ~60% of the phone screen height per swipe regardless of Device Hub sidebar/zoom.
mirror_harvest_swipe_coords :: proc(
	snap: ^Ui_Snapshot,
	app_name: string,
	cx, cy, cw, ch: f32,
	direction: string,
	scroll_dy: f32,
) -> (x0, y0, x1, y1: f32) {
	if cw > 0.15 && ch > 0.15 {
		mx := clamp(cx + cw * 0.50, f32(0.08), f32(0.92))
		my := clamp(cy + ch * 0.50, f32(0.15), f32(0.85))
		switch strings.to_lower(strings.trim_space(direction), context.temp_allocator) {
		case "up":
			return mx, clamp(cy + ch * 0.20, f32(0.14), f32(0.82)), mx, clamp(cy + ch * 0.80, f32(0.18), f32(0.88))
		case "right":
			return clamp(cx + cw * 0.82, f32(0.12), f32(0.92)), my, clamp(cx + cw * 0.18, f32(0.08), f32(0.88)), my
		case "left":
			return clamp(cx + cw * 0.18, f32(0.08), f32(0.88)), my, clamp(cx + cw * 0.82, f32(0.12), f32(0.92)), my
		case:
			// Default "down": scroll content down by dragging finger up from 80% -> 20% of phone height.
			return mx, clamp(cy + ch * 0.80, f32(0.18), f32(0.88)), mx, clamp(cy + ch * 0.20, f32(0.14), f32(0.82))
		}
	}
	return iphone_mirror_scroll_coords(snap, app_name, nil, 0, 0, 0, scroll_dy)
}

// Returns true only when `label` matches iOS SpringBoard's localized Home Screen Search pill
// (e.g. "Search", "Q Search", "Q Búsqueda", "Buscar", "Rechercher", "Suche", "検索", etc.).
// Requiring an explicit Search-pill label prevents false positives on in-app UI (e.g. TikTok
// profiles, lists, or chat composers that happen to render short text near y=0.75).
iphone_is_homescreen_search_pill_label :: proc(label: string) -> bool {
	s := strings.trim_space(label)
	if len(s) == 0 || len(s) > 28 do return false
	low := strings.to_lower(s, context.temp_allocator)
	// Vision OCR often reads the magnifying-glass glyph before Search as "q ", "o ", "0 ", "• ", or "🔍 ".
	if sp := strings.index_byte(low, ' '); sp > 0 && sp <= 4 {
		prefix := low[:sp]
		if prefix == "q" || prefix == "o" || prefix == "0" || prefix == "a" || prefix == "•" || prefix == "🔍" {
			low = strings.trim_space(low[sp + 1:])
		}
	}
	low = strings.trim_left(low, "qQ•·.- ")
	switch low {
	case "search", "búsqueda", "busqueda", "buscar", "rechercher", "suche",
	     "cerca", "pesquisar", "zoeken", "sök", "sok", "caută", "cauta",
	     "検索", "검색", "搜索", "搜尋", "поиск", "ara":
		return true
	}
	return false
}

// On iOS Home Screen, Vision OCR detects the tiny 11pt app caption underneath each
// 60x60 app icon (which SpringBoard ignores if tapped directly). When the snapshot is
// an iOS Home Screen (verified by a localized dock Search pill in y=[0.73, 0.83]) and the
// tapped OCR label is a compact app caption above the pill, lift the tap center onto the icon.
iphone_mirror_adjust_tap_y :: proc(snap: ^Ui_Snapshot, app_name: string, target_node: ^Ui_Node, tx, ty: f32) -> f32 {
	if snap == nil || target_node == nil do return ty
	if !(.Ocr_Derived in target_node.flags) do return ty
	b := target_node.bounds
	if b.y < 0.16 || b.y > 0.74 || b.h <= 0 || b.h >= 0.024 || b.w >= 0.18 do return ty

	// Locate the iPhone horizontal center and verify a genuine Home Screen Search pill exists below.
	phone_cx: f32 = strings.equal_fold(app_name, "Device Hub") ? 0.61 : 0.50
	min_x: f32 = 1.0
	max_x: f32 = 0.0
	ocr_n := 0
	for n in snap.nodes {
		if !(.Ocr_Derived in n.flags) || n.bounds.w <= 0 do continue
		min_x = min(min_x, n.bounds.x)
		max_x = max(max_x, n.bounds.x + n.bounds.w)
		ocr_n += 1
	}
	if ocr_n >= 2 && max_x > min_x {
		phone_cx = clamp((min_x + max_x) * 0.5, f32(0.25), f32(0.85))
	}

	has_search_pill := false
	for i in 0 ..< len(snap.nodes) {
		n := snap.nodes[i]
		if !(.Ocr_Derived in n.flags) do continue
		if n.bounds == b && n.label == target_node.label do continue // Never self-match!
		nb := n.bounds
		ncx := nb.x + nb.w * 0.5
		if nb.y >= 0.73 && nb.y <= 0.83 && nb.h > 0 && nb.h <= 0.032 && nb.w <= 0.16 && abs(ncx - phone_cx) <= 0.07 {
			if iphone_is_homescreen_search_pill_label(n.label) {
				has_search_pill = true
				break
			}
		}
	}
	if !has_search_pill do return ty
	return clamp(b.y - 0.036, f32(0.10), ty)
}

when ODIN_OS == .Linux {
	@(default_calling_convention = "c")
	foreign cua_shims {
		cua_linux_more        :: proc(more: bool) ---
		cua_linux_done        :: proc() ---
		cua_linux_elements    :: proc() -> bool ---
		cua_linux_settle      :: proc(window_id: u32, max_ms: i32) ---
		cua_linux_opened_app_owns :: proc(pid: i32, app_class: cstring, started: i32) -> bool ---
		cua_linux_open_begins  :: proc() ---
		cua_linux_front_window :: proc() -> u32 ---
		cua_linux_focus_window :: proc(window_id: u32) -> bool ---
		cua_linux_person_chose :: proc(window_id: u32) -> bool ---
		cua_linux_input_error :: proc() -> cstring ---
		cua_linux_start       :: proc(argv: [^]cstring) -> bool ---
	}
}

desktop_input_error :: proc(fallback: string) -> string {
	when ODIN_OS == .Linux {
		if msg := string(cua_linux_input_error()); len(msg) > 0 do return msg
	}
	return fallback
}

// A refused Wayland click must stop fill/clear before Ctrl+A or Backspace.
desktop_focus_field :: proc(info: Surface_Info, x, y: f32, double := false) -> bool {
	clicked := hid_post_mouse_locked(info.pid, info.window_id, x, y, false, double, info.is_chromium)
	when ODIN_OS == .Linux do return clicked
	return true
}

// ── Fine-Grained Per-PID HID Injection Locks (Multi-Device Fleet Mode) ──────
// Acquires `coord_pid_lock(pid)` ONLY for the brief ~15-20ms OS HID/AX injection
// so concurrent `mirror:<wid>` windows inside Device Hub run SkyLight capture,
// Vision OCR, settle waits, and Reflex ANE RPCs 100% lock-free in parallel.

@(private = "file")
hid_post_mouse_locked :: proc(
	pid: i32,
	window_id: u32,
	norm_x, norm_y: f32,
	is_right, is_double, is_chromium: bool,
	method_out: [^]u8 = nil,
	method_cap: i32 = 0,
) -> bool {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return cua_hal_post_mouse_ex(pid, window_id, norm_x, norm_y, is_right, is_double, is_chromium, method_out, method_cap)
}

hid_post_key_locked :: proc(
	pid: i32,
	window_id: u32,
	key_name: cstring,
	mods: u32,
	physical_keycode_only: bool,
	method_out: [^]u8 = nil,
	method_cap: i32 = 0,
) -> bool {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return cua_hal_post_key_named(pid, window_id, key_name, mods, physical_keycode_only, method_out, method_cap)
}

hid_post_text_locked :: proc(
	pid: i32,
	window_id: u32,
	utf8_text: cstring,
	physical_keycode_only: bool,
	method_out: [^]u8 = nil,
	method_cap: i32 = 0,
) -> bool {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return cua_hal_post_text_ex(pid, window_id, utf8_text, physical_keycode_only, method_out, method_cap)
}

@(private = "file")
hid_post_swipe_locked :: proc(
	pid: i32,
	window_id: u32,
	x0, y0, x1, y1: f32,
	duration_ms: u16,
	inertia: bool,
) -> bool {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return cua_hal_post_swipe_ex(pid, window_id, x0, y0, x1, y1, duration_ms, inertia)
}

hid_post_drag_locked :: proc(
	pid: i32,
	window_id: u32,
	x0, y0, x1, y1: f32,
	duration_ms: u16,
	mods: u32,
) -> bool {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return cua_hal_post_drag_ex(pid, window_id, x0, y0, x1, y1, duration_ms, mods)
}

hid_post_trackpad_gesture_locked :: proc(
	window_id: u32,
	pid: i32,
	kind: i32,
	x, y, value, dx, dy: f64,
	steps, duration_ms: i32,
) -> i32 {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return i32(cua_hal_post_trackpad_gesture(
		window_id, c.int(pid), c.int(kind),
		x, y, value, dx, dy,
		c.int(steps), c.int(duration_ms),
	))
}

hid_paste_text_locked :: proc(
	pid: i32,
	window_id: u32,
	utf8_text: cstring,
	physical_keycode_only: bool,
) -> bool {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return cua_hal_paste_text(pid, window_id, utf8_text, physical_keycode_only)
}

@(private = "file")
hid_paste_files_locked :: proc(
	pid: i32,
	window_id: u32,
	paths: [^]cstring,
	count: i32,
	physical_keycode_only: bool,
) -> bool {
	g := coord_pid_lock(pid)
	defer coord_pid_unlock(g)
	return cua_hal_paste_files(pid, window_id, paths, count, physical_keycode_only)
}

@(private = "file")
desktop_exec_action :: proc(reg: ^Surface_Registry, info: Surface_Info, snap: ^Ui_Snapshot, act: Action, target_node: ^Ui_Node, tx, ty: f32) -> (ok: bool, err: string, method: string, verified: bool) {
	if action_is_mutating(act) {
		if blocked, reason := self_guard_check_surface(info, context.temp_allocator); blocked {
			return false, reason, "self_guard_refused", false
		}
	}
	tx, ty := tx, ty
	when ODIN_OS == .Linux {
		// The app didn't say where this element is (linux_cua_shim.c), so there is no point to click.
		if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.bounds.w <= 0 && target_node.bounds.h <= 0 do tx, ty = -1, -1
	}
	mbuf: [64]u8
	phys_keys := info.kind == .Iphone_Mirror
	switch a in act {
	case Act_Click:
		if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 {
			g := coord_pid_lock(info.pid)
			rc := cua_hal_ax_click(info.pid, info.window_id, target_node.native_id, a.right, a.double, &mbuf[0], i32(len(mbuf)))
			coord_pid_unlock(g)
			m := strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator)
			switch rc {
			case CUA_ACT_OK_VERIFIED:    return true, "", m, true
			case CUA_ACT_OK_UNVERIFIED:  return true, "", m, false
			case CUA_ACT_STALE_REF:
				if info.kind == .Iphone_Mirror do mirror_layout_cache_invalidate(info.window_id)
				return false, "stale_ref: element changed or disappeared; observe again", "stale_ref", false
			case CUA_ACT_POLICY_REFUSED: return false, "refused: security/system prompt is protected", m, false
			}
		}
		tap_y := info.kind == .Iphone_Mirror ? iphone_mirror_adjust_tap_y(snap, info.app_or_url, target_node, tx, ty) : ty
		if info.kind == .Iphone_Mirror && a.expect_change {
			cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
			pre_hash := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
			if !hid_post_mouse_locked(info.pid, info.window_id, tx, tap_y, a.right, a.double, info.is_chromium, &mbuf[0], i32(len(mbuf))) {
				return false, desktop_input_error("background click failed"), "", false
			}
			if pre_hash != 0 {
				changed, _ := mirror_wait_frame_change(info.window_id, cx, cy, cw, ch, pre_hash, 15, 180)
				if !changed {
					// Tap may have been swallowed by a decelerating scroll view; retry once automatically.
					_ = hid_post_mouse_locked(info.pid, info.window_id, tx, tap_y, a.right, a.double, info.is_chromium, &mbuf[0], i32(len(mbuf)))
					return true, "", "skylight_touch_retry", false
				}
			}
			return true, "", strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), false
		}
		if hid_post_mouse_locked(info.pid, info.window_id, tx, tap_y, a.right, a.double, info.is_chromium, &mbuf[0], i32(len(mbuf))) {
			return true, "", strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), false
		}
		return false, desktop_input_error("background click failed"), "", false

	case Act_Fill:
		if len(a.select_text) > 0 {
			if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 {
				g := coord_pid_lock(info.pid)
				rc := cua_hal_ax_select_text(
					info.pid, info.window_id, target_node.native_id,
					strings.clone_to_cstring(a.select_text, context.temp_allocator),
					len(a.text) > 0 ? strings.clone_to_cstring(a.text, context.temp_allocator) : nil,
					i32(a.nth), &mbuf[0], i32(len(mbuf)),
				)
				coord_pid_unlock(g)
				m := strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator)
				switch rc {
				case CUA_ACT_OK_VERIFIED:
					if a.submit do _ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
					return true, "", m, true
				case CUA_ACT_OK_UNVERIFIED:
					if a.submit do _ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
					return true, "", m, false
				case CUA_ACT_STALE_REF:      return false, "stale_ref: text field changed; observe again", "stale_ref", false
				case CUA_ACT_POLICY_REFUSED: return false, "refused: field is protected", m, false
				}
			}
			// Visual phrase selection anywhere (Gmail, Docs, Figma, PDFs, Mail, Notes) via
			// Reflex `ocr_span` (`VNRecognizedText.boundingBoxForRange:` on live 120 Hz SCStream).
			if sx, sy, ex, ey, _, sok := reflex_sidecar_ocr_span(info.window_id, info.pid, a.select_text, 0, 0, 1, 1, a.nth); sok {
				if hid_post_drag_locked(info.pid, info.window_id, sx, sy, ex, ey, 45, 0) {
					if len(a.text) > 0 {
						time.sleep(18 * time.Millisecond)
						ctext := strings.clone_to_cstring(a.text, context.temp_allocator)
						if !(a.paste && hid_paste_text_locked(info.pid, info.window_id, ctext, phys_keys)) {
							_ = hid_post_text_locked(info.pid, info.window_id, ctext, phys_keys, nil, 0)
						}
					}
					if a.submit {
						time.sleep(18 * time.Millisecond)
						_ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
					}
					return true, "", "reflex_ocr_span", true
				}
			}
			return false, fmt.tprintf("select_text %q not found", a.select_text), "select_text", false
		}
		if a.mode != .Replace {
			// Insert / Start / End: try Accessibility AXSelectedText / AXSelectedTextRange first
			// (zero clicking, exact caret preserved, no AXValue overwrite).
			if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 {
				ax_mode: i32 = 1
				if a.mode == .Start do ax_mode = 2
				else if a.mode == .End do ax_mode = 3
				g := coord_pid_lock(info.pid)
				rc := cua_hal_ax_insert_text(info.pid, info.window_id, target_node.native_id, strings.clone_to_cstring(a.text, context.temp_allocator), ax_mode, &mbuf[0], i32(len(mbuf)))
				coord_pid_unlock(g)
				m := strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator)
				switch rc {
				case CUA_ACT_OK_VERIFIED:
					if a.submit do _ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
					return true, "", m, true
				case CUA_ACT_OK_UNVERIFIED:
					if a.submit do _ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
					return true, "", m, false
				case CUA_ACT_STALE_REF:      return false, "stale_ref: text field changed or disappeared; observe again", "stale_ref", false
				case CUA_ACT_POLICY_REFUSED: return false, "refused: field is protected (security prompt or filename)", m, false
				}
			}
			// Fallback: never click center for .Insert when AX already focused the field;
			// for .Start/.End or OCR-derived iPhone/canvas refs, tap to focus first.
			if target_node != nil && (a.mode != .Insert || .Ocr_Derived in target_node.flags) {
				if !desktop_focus_field(info, tx, ty) {
					return false, desktop_input_error("Could not focus the field."), "", false
				}
				if phys_keys do time.sleep(120 * time.Millisecond)
			}
			if !phys_keys {
				if a.mode == .Start do _ = hid_post_key_locked(info.pid, info.window_id, "ArrowUp", 8, false, nil, 0)
				if a.mode == .End   do _ = hid_post_key_locked(info.pid, info.window_id, "ArrowDown", 8, false, nil, 0)
			}
			// Honor `paste: true` (and automatically use atomic clipboard paste for multi-row TSV /
			// formula blocks or apps whose Surface_Profile requests atomic_table_paste so `=SUM(...)`
			// never triggers formula-editor drift!).
			prof_ins, has_prof_ins := surface_profile_lookup(info.app_or_url)
			// Not on Linux: the Escape before it would reach a terminal or an editor, and typing a tab works.
			is_sheet_tsv := ODIN_OS != .Linux && info.kind == .Desktop_Window && (strings.contains(a.text, "\t") || (strings.contains(a.text, "\n") && (strings.contains(a.text, "=") || (has_prof_ins && prof_ins.atomic_table_paste))))
			want_paste := a.paste || is_sheet_tsv
			if is_sheet_tsv && !phys_keys {
				// Ensure cell-selection mode (not text-edit mode) before atomic TSV paste!
				_ = hid_post_key_locked(info.pid, info.window_id, "Escape", 0, false, nil, 0)
				time.sleep(20 * time.Millisecond)
			}
			ok_t := true
			used_paste_ins := false
			if len(a.text) > 0 {
				ctext := strings.clone_to_cstring(a.text, context.temp_allocator)
				if want_paste && hid_paste_text_locked(info.pid, info.window_id, ctext, phys_keys) {
					used_paste_ins = true
				} else {
					ok_t = hid_post_text_locked(info.pid, info.window_id, ctext, phys_keys, &mbuf[0], i32(len(mbuf)))
				}
			}
			if a.submit && (ODIN_OS != .Linux || ok_t) {
				if phys_keys do time.sleep(20 * time.Millisecond)
				_ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
			}
			return ok_t, ok_t ? "" : desktop_input_error("background typing failed"), used_paste_ins ? "clipboard_paste" : strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), false
		}
		// Direct AXValue atomic write fast-path for `fill` on AXTextArea / editable text fields
		// (even when caller omitted `ref`, auto-target the focused or primary large editable AXTextArea
		// so Arabic/Spanish/emoji replace atomically without Cmd+A races or prepending!).
		ax_fill_node := target_node
		if ax_fill_node == nil && info.kind == .Desktop_Window && !phys_keys && snap != nil {
			best_area: f32 = 0
			for &sn in snap.nodes {
				if sn.role != .Text_Field || !(.Editable in sn.flags) || (.Ocr_Derived in sn.flags) || sn.native_id == 0 do continue
				if .Focused in sn.flags {
					ax_fill_node = &sn
					break
				}
				area := sn.bounds.w * sn.bounds.h
				if sn.bounds.w >= 0.30 && sn.bounds.h >= 0.25 && area > best_area {
					best_area = area
					ax_fill_node = &sn
				}
			}
		}
		if ax_fill_node != nil && !(.Ocr_Derived in ax_fill_node.flags) && ax_fill_node.native_id > 0 {
			g := coord_pid_lock(info.pid)
			rc := cua_hal_ax_set_value_verified(info.pid, info.window_id, ax_fill_node.native_id, strings.clone_to_cstring(a.text, context.temp_allocator), false, &mbuf[0], i32(len(mbuf)))
			coord_pid_unlock(g)
			m := strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator)
			switch rc {
			case CUA_ACT_OK_VERIFIED:
				if a.submit do _ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
				return true, "", m, true
			case CUA_ACT_OK_UNVERIFIED:
				if a.submit do _ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
				return true, "", m, false
			case CUA_ACT_STALE_REF:      return false, "stale_ref: text field changed or disappeared; observe again", "stale_ref", false
			case CUA_ACT_POLICY_REFUSED: return false, "refused: field is protected (security prompt or filename)", m, false
			case CUA_ACT_WEB_EDITOR_PRESERVE:
				// Rich-text AXWebArea (e.g. Apple Mail Compose/Reply "message body"):
				// NEVER Cmd+A + Backspace over signatures/quoted replies! Click top-left of the
				// AXWebArea in background to prime WebKit's first responder, move caret to top
				// (Cmd+Up), and atomically paste via Edit > Paste (zero dropped chunks before Send!).
				if target_node != nil {
					top_x := clamp(target_node.bounds.x + min(f32(0.04), target_node.bounds.w * 0.15), f32(0.01), f32(0.99))
					top_y := clamp(target_node.bounds.y + min(f32(0.03), target_node.bounds.h * 0.12), f32(0.01), f32(0.99))
					if !desktop_focus_field(info, top_x, top_y) {
						return false, desktop_input_error("Could not focus the field."), "", false
					}
					time.sleep(35 * time.Millisecond)
				}
				if !phys_keys {
					_ = hid_post_key_locked(info.pid, info.window_id, "ArrowUp", 8, false, nil, 0)
					time.sleep(25 * time.Millisecond)
				}
				ok_w := true
				if len(a.text) > 0 {
					ctext := strings.clone_to_cstring(a.text, context.temp_allocator)
					ok_w = hid_paste_text_locked(info.pid, info.window_id, ctext, phys_keys)
					if !ok_w {
						ok_w = hid_post_text_locked(info.pid, info.window_id, ctext, phys_keys, &mbuf[0], i32(len(mbuf)))
					}
				}
				if a.submit && (ODIN_OS != .Linux || ok_w) do _ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
				return ok_w, ok_w ? "" : desktop_input_error("background typing failed"), "ax_web_preserve", false
			}
		}
		// Fallback: click target -> clear existing draft (or fast-path when empty composer) -> typed text.
		empty_composer_fast := phys_keys && mirror_composer_is_empty(snap, target_node)
		if empty_composer_fast {
			cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
			pre_hash := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
			if !desktop_focus_field(info, tx, ty) {
				return false, desktop_input_error("Could not focus the field."), "", false
			}
			if pre_hash != 0 {
				_, _ = mirror_wait_frame_change(info.window_id, cx, cy, cw, ch, pre_hash, 15, 120)
			} else {
				time.sleep(90 * time.Millisecond)
			}
		} else {
			// Guard against presentation/canvas shape-deletion catastrophe (e.g. Apple Keynote
			// exposes selected slide placeholders as AXTextArea BEFORE entering text-edit mode;
			// single-click + Cmd+A + Backspace selects & deletes ALL shapes on the slide!).
			// Consult Surface_Profile (`text_enter_double_click`) + AX position heuristic.
			prof_rep, has_prof_rep := surface_profile_lookup(info.app_or_url)
			is_slide_placeholder := info.kind == .Desktop_Window && target_node != nil && (
				(has_prof_rep && prof_rep.text_enter_double_click) ||
				strings.contains(target_node.label, "Position:")
			)
			if !phys_keys || target_node != nil || len(a.name) > 0 || spatial_anchor_active(a.spatial) {
				if !desktop_focus_field(info, tx, ty, is_slide_placeholder) {
					return false, desktop_input_error("Could not focus the field."), "", false
				}
				if is_slide_placeholder do time.sleep(45 * time.Millisecond)
				if phys_keys do time.sleep(120 * time.Millisecond)
			}
			if !is_slide_placeholder {
				if info.kind == .Desktop_Window && !phys_keys {
					g_sc := coord_pid_lock(info.pid)
					rc_sc := cua_hal_ax_invoke_shortcut(info.pid, info.window_id, "a", 8, nil, 0)
					coord_pid_unlock(g_sc)
					if rc_sc != CUA_ACT_OK_VERIFIED {
						_ = hid_post_key_locked(info.pid, info.window_id, "a", 8, phys_keys, nil, 0)
					}
				} else {
					_ = hid_post_key_locked(info.pid, info.window_id, "a", 8, phys_keys, nil, 0)
				}
				if phys_keys do time.sleep(18 * time.Millisecond)
				_ = hid_post_key_locked(info.pid, info.window_id, "Backspace", 0, phys_keys, nil, 0)
				if phys_keys do time.sleep(18 * time.Millisecond)
			}
		}
		ok_t := true
		used_paste := false
		if len(a.text) > 0 {
			ctext := strings.clone_to_cstring(a.text, context.temp_allocator)
			if a.paste && hid_paste_text_locked(info.pid, info.window_id, ctext, phys_keys) {
				used_paste = true
			} else {
				ok_t = hid_post_text_locked(info.pid, info.window_id, ctext, phys_keys, &mbuf[0], i32(len(mbuf)))
			}
		}
		if a.submit && (ODIN_OS != .Linux || ok_t) {
			if phys_keys do time.sleep(20 * time.Millisecond)
			_ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
		}
		return ok_t, ok_t ? "" : desktop_input_error("background typing failed"), used_paste ? "clipboard_paste" : strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), false

	case Act_Clear:
		if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 {
			g := coord_pid_lock(info.pid)
			rc := cua_hal_ax_set_value_verified(info.pid, info.window_id, target_node.native_id, "", true, &mbuf[0], i32(len(mbuf)))
			coord_pid_unlock(g)
			if rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED {
				return true, "", strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), rc == CUA_ACT_OK_VERIFIED
			}
			if rc == CUA_ACT_STALE_REF do return false, "stale_ref: element changed; observe again", "stale_ref", false
		}
		if !desktop_focus_field(info, tx, ty) {
			return false, desktop_input_error("Could not focus the field."), "", false
		}
		if phys_keys do time.sleep(120 * time.Millisecond)
		if info.kind == .Desktop_Window && !phys_keys {
			g_sc := coord_pid_lock(info.pid)
			rc_sc := cua_hal_ax_invoke_shortcut(info.pid, info.window_id, "a", 8, nil, 0)
			coord_pid_unlock(g_sc)
			if rc_sc != CUA_ACT_OK_VERIFIED {
				_ = hid_post_key_locked(info.pid, info.window_id, "a", 8, phys_keys, nil, 0)
			}
		} else {
			_ = hid_post_key_locked(info.pid, info.window_id, "a", 8, phys_keys, nil, 0)
		}
		if phys_keys do time.sleep(18 * time.Millisecond)
		ok_c := hid_post_key_locked(info.pid, info.window_id, "Backspace", 0, phys_keys, &mbuf[0], i32(len(mbuf)))
		return ok_c, ok_c ? "" : desktop_input_error("clear failed"), strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), false

	case Act_Select:
		if target_node != nil && !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 {
			g := coord_pid_lock(info.pid)
			rc := cua_hal_ax_select(info.pid, info.window_id, target_node.native_id, strings.clone_to_cstring(a.text, context.temp_allocator), &mbuf[0], i32(len(mbuf)))
			coord_pid_unlock(g)
			if rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED {
				return true, "", strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), rc == CUA_ACT_OK_VERIFIED
			}
			if rc == CUA_ACT_STALE_REF do return false, "stale_ref: select control changed; observe again", "stale_ref", false
			if rc == CUA_ACT_POLICY_REFUSED do return false, "refused: security/system prompt is protected", "security_prompt_refused", false
		}
		return false, "select failed on desktop control", "", false

	case Act_Key:
		if allowed, reason := cua_desktop_destructive_key_allowed(reg, info, a.key, a.mods, a.force_user_window, context.temp_allocator); !allowed {
			return false, reason, "ownership_guard_refused", false
		}
		// On background macOS AppKit windows, single-key Command shortcuts (Cmd+A/S/C/V/Z/N/1..9)
		// often drop silently over CGEventPostToPid; invoke the matching AXMenuBar item by
		// AXMenuItemCmdChar + AXMenuItemCmdModifiers (100% language-independent) first, falling back to HID.
		if info.kind == .Desktop_Window && !phys_keys && (a.mods & 8) != 0 && len(a.key) == 1 {
			ckey := strings.clone_to_cstring(a.key, context.temp_allocator)
			g_sc := coord_pid_lock(info.pid)
			rc_sc := cua_hal_ax_invoke_shortcut(info.pid, info.window_id, ckey, u32(a.mods), &mbuf[0], i32(len(mbuf)))
			coord_pid_unlock(g_sc)
			if rc_sc == CUA_ACT_OK_VERIFIED || rc_sc == CUA_ACT_OK_UNVERIFIED {
				return true, "", strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), rc_sc == CUA_ACT_OK_VERIFIED
			}
		}
		ok_k := hid_post_key_locked(info.pid, info.window_id, strings.clone_to_cstring(a.key, context.temp_allocator), u32(a.mods), phys_keys, &mbuf[0], i32(len(mbuf)))
		return ok_k, ok_k ? "" : desktop_input_error("key press failed"), strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), false

	case Act_Scroll:
		if info.kind == .Iphone_Mirror {
			x0, y0, x1, y1 := iphone_mirror_scroll_coords(snap, info.app_or_url, target_node, tx, ty, a.dx, a.dy)
			ok_s := hid_post_swipe_locked(info.pid, info.window_id, x0, y0, x1, y1, 240, false)
			return ok_s, ok_s ? "" : "touch scroll failed", "skylight_touch_scroll", false
		}
		nid := target_node != nil ? target_node.native_id : 0
		g := coord_pid_lock(info.pid)
		rc := cua_hal_ax_scroll(info.pid, info.window_id, nid, tx, ty, a.dx, a.dy, &mbuf[0], i32(len(mbuf)))
		coord_pid_unlock(g)
		ok := rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED
		return ok, ok ? "" : desktop_input_error("scroll failed"), strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), rc == CUA_ACT_OK_VERIFIED

	case Act_Scroll_To:
		if target_node == nil || target_node.native_id == 0 do return false, "scroll_to requires a ref", "", false
		g := coord_pid_lock(info.pid)
		rc := cua_hal_ax_scroll_to(info.pid, target_node.native_id)
		coord_pid_unlock(g)
		return rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED, rc == CUA_ACT_STALE_REF ? "stale_ref: observe again" : "", "ax_scroll_to", false

	case Act_Scroll_To_Top:
		ok_top := hid_post_key_locked(info.pid, info.window_id, "ArrowUp", 8, phys_keys, &mbuf[0], i32(len(mbuf)))
		return ok_top, ok_top ? "" : desktop_input_error("scroll_to_top failed"), strings.clone(cstr_buf_to_string(mbuf[:]), context.temp_allocator), false

	case Act_Harvest_List:
		return true, "", "", false

	case Act_Patch_Text:
		return doc_surgery_exec_desktop(info, snap, target_node, a)

	case Act_Hover:
		nid := target_node != nil ? target_node.native_id : 0
		dmg_tok := (!reg.mock_only && info.window_id != 0) ? damage_settle_arm(info.window_id) : 0
		g := coord_pid_lock(info.pid)
		rc := cua_hal_ax_hover(info.pid, info.window_id, nid, tx, ty)
		coord_pid_unlock(g)
		ok_h := rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED
		if ok_h && dmg_tok != 0 {
			// End hover-reveal settle immediately on first repainted frame (180 ms ceiling).
			_, _ = damage_settle_wait(info.window_id, dmg_tok, 180, 0)
		}
		return ok_h, ok_h ? "" : desktop_input_error("hover failed"), "skylight_hover", false

	case Act_Swipe:
		ok_s := hid_post_swipe_locked(info.pid, info.window_id, a.x0, a.y0, a.x1, a.y1, a.duration_ms, !a.no_inertia)
		return ok_s, ok_s ? "" : "swipe failed", a.no_inertia ? "skylight_swipe_no_inertia" : "skylight_swipe", false

	case Act_Drag:
		ok_d := hid_post_drag_locked(info.pid, info.window_id, a.x0, a.y0, a.x1, a.y1, a.duration_ms, u32(a.mods))
		return ok_d, ok_d ? "" : desktop_input_error("drag failed"), "skylight_drag", false

	case Act_Gesture:
		rc := hid_post_trackpad_gesture_locked(
			info.window_id, info.pid, i32(a.gesture),
			f64(tx), f64(ty), a.value, a.dx, a.dy,
			i32(a.steps), i32(a.duration_ms),
		)
		if rc == 0 {
			return true, "", fmt.tprintf("skylight_gesture_%s", gesture_kind_str(a.gesture)), false
		}
		if rc == -2 {
			return false, "trackpad gesture rejected by macOS NSEvent runtime validation", "skylight_gesture_invalid", false
		}
		if rc == -3 {
			return false, fmt.tprintf("trackpad gesture %q is not supported on this platform", gesture_kind_str(a.gesture)), "gesture_unsupported", false
		}
		return false, fmt.tprintf("trackpad gesture %q failed", gesture_kind_str(a.gesture)), "skylight_gesture_failed", false

	case Act_Goto:
		if info.kind == .Iphone_Mirror {
			u := strings.trim_space(a.url)
			if strings.equal_fold(u, "home") {
				ok_h := hid_post_key_locked(info.pid, info.window_id, "h", 8 /* Cmd+H */, true, nil, 0)
				return ok_h, ok_h ? "" : "iOS home shortcut failed", "skylight_ios_home", false
			}
			if strings.has_prefix(u, "app:") || strings.has_prefix(u, "http://") || strings.has_prefix(u, "https://") {
				query := strings.has_prefix(u, "app:") ? strings.trim_space(u[4:]) : u
				if len(query) == 0 do return false, "empty app/url target for iOS Spotlight launch", "", false
				cx, cy, cw, ch, pre_hash := surface_frame_roi_and_hash(info)
				if !hid_post_key_locked(info.pid, info.window_id, "Space", 8 /* Cmd+Space */, true, nil, 0) {
					return false, "iOS Spotlight shortcut failed", "", false
				}
				_ = mirror_wait_spotlight_ready(info.window_id, cx, cy, cw, ch, pre_hash, info.pid)
				dmg_type := (!reg.mock_only && info.window_id != 0) ? damage_settle_arm(info.window_id) : 0
				_ = hid_post_text_locked(info.pid, info.window_id, strings.clone_to_cstring(query, context.temp_allocator), true, nil, 0)
				_, _ = damage_settle_wait(info.window_id, dmg_type, 160, 160)
				dmg_enter := (!reg.mock_only && info.window_id != 0) ? damage_settle_arm(info.window_id) : 0
				ok_e := hid_post_key_locked(info.pid, info.window_id, "Enter", 0, true, nil, 0)
				_, _ = damage_settle_wait(info.window_id, dmg_enter, 380, 380)
				return ok_e, ok_e ? "" : "iOS Spotlight launch failed", "skylight_ios_spotlight_open", false
			}
		}
		if info.kind == .Iphone_Mirror && strings.equal_fold(strings.trim_space(a.url), "back") {
			bx, by: f32
			used_ocr := false
			// 1. If OCR detected an explicit top-left "<" / "Back" / "Atrás" nav button, tap it directly (30ms, zero carousel/keyboard conflicts).
			if snap != nil {
				best_back: ^Ui_Node = nil
				for i in 0 ..< len(snap.nodes) {
					n := &snap.nodes[i]
					if !(.Ocr_Derived in n.flags) || n.bounds.w <= 0 || n.bounds.h <= 0 do continue
					lbl := strings.trim_space(n.label)
					if n.bounds.y < 0.34 && (lbl == "<" || lbl == "‹" || lbl == "←" ||
					   strings.equal_fold(lbl, "Back") || strings.equal_fold(lbl, "Atrás") ||
					   strings.equal_fold(lbl, "top-left icon")) {
						if best_back == nil || n.bounds.x < best_back.bounds.x {
							best_back = n
						}
					}
				}
				if best_back != nil {
					bx = best_back.bounds.x + best_back.bounds.w * 0.5
					by = best_back.bounds.y + best_back.bounds.h * 0.5
					used_ocr = true
				}
			}
			// 2. Phone-relative top-left nav-bar back button fallback (always hits the iOS `<`
			// chevron cleanly inside the cached phone bezel without ever triggering a horizontal tab/carousel swipe).
			if !used_ocr {
				bx, by = iphone_mirror_map_phone_point(info, 0.112, 0.118)
			}
			cx, cy, cw, ch: f32
			pre_hash: u64
			if a.expect_change {
				cx, cy, cw, ch, pre_hash = surface_frame_roi_and_hash(info)
			}
			Back_Ctx :: struct {
				pid:            i32,
				window_id:      u32,
				bx, by:         f32,
				cx, cy, cw, ch: f32,
			}
			bctx := Back_Ctx{
				pid       = info.pid,
				window_id = info.window_id,
				bx        = bx,
				by        = by,
				cx        = cx,
				cy        = cy,
				cw        = cw,
				ch        = ch,
			}
			bres := mirror_exec_back_with_expect_change(
				a.expect_change,
				pre_hash,
				MIRROR_BACK_RETRY_DELAY_MS,
				&bctx,
				proc(ud: rawptr) -> bool {
					c := (^Back_Ctx)(ud)
					return hid_post_mouse_locked(c.pid, c.window_id, c.bx, c.by, false, false, false, nil, 0)
				},
				proc(ph: u64, ud: rawptr) -> bool {
					c := (^Back_Ctx)(ud)
					changed, _ := mirror_wait_frame_change(c.window_id, c.cx, c.cy, c.cw, c.ch, ph, MIRROR_BACK_CHANGE_POLL_MS, MIRROR_BACK_CHANGE_CAP_MS)
					return changed
				},
				proc(ud: rawptr) -> u64 {
					c := (^Back_Ctx)(ud)
					if c.window_id == 0 do return 0
					return cua_hal_window_frame_hash(c.window_id, c.cx, c.cy, c.cw, c.ch)
				},
				proc(ms: int, _: rawptr) {
					if ms > 0 do time.sleep(time.Duration(ms) * time.Millisecond)
				},
			)
			delivery := used_ocr ? (bres.retried ? "skylight_back_tap_retry" : "skylight_back_tap") : (bres.retried ? "skylight_back_phone_tap_retry" : "skylight_back_phone_tap")
			err_s := used_ocr ? "back tap failed" : "phone-relative back tap failed"
			return bres.ok, bres.ok ? "" : err_s, delivery, false
		}
		return false, "goto is not supported on desktop surfaces", "", false

	case Act_Menu:
		if allowed, reason := cua_desktop_destructive_menu_allowed(reg, info, a.path, a.force_user_window, context.temp_allocator); !allowed {
			return false, reason, "ownership_guard_refused", false
		}
		ebuf: [160]u8
		cpath := strings.clone_to_cstring(a.path, context.temp_allocator)
		// Try direct AXMenuBar invocation first (zero activation, zero 25ms sleep!).
		// Only prime the background document window on retry when NSMenu validation reports disabled.
		g := coord_pid_lock(info.pid)
		rc := cua_hal_ax_invoke_menu(info.pid, cpath, &ebuf[0], i32(len(ebuf)))
		coord_pid_unlock(g)
		if rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED {
			return true, "", "ax_menu", true
		}
		err_s := cstr_buf_to_string(ebuf[:])
		if info.window_id != 0 && strings.contains(err_s, "disabled") {
			gp := coord_pid_lock(info.pid)
			_ = cua_hal_prime_window(info.pid, info.window_id, true)
			coord_pid_unlock(gp)
			time.sleep(25 * time.Millisecond)
			ebuf = {}
			g1 := coord_pid_lock(info.pid)
			rc = cua_hal_ax_invoke_menu(info.pid, cpath, &ebuf[0], i32(len(ebuf)))
			coord_pid_unlock(g1)
			if rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED {
				return true, "", "ax_menu_primed", true
			}
			err_s = cstr_buf_to_string(ebuf[:])
			if strings.contains(err_s, "disabled") {
				// Dismiss any open menu, click inside document content area to establish firstResponder, and retry once.
				_ = hid_post_key_locked(info.pid, info.window_id, "Escape", 0, false, nil, 0)
				time.sleep(40 * time.Millisecond)
				dmg_click := (!reg.mock_only && info.window_id != 0) ? damage_settle_arm(info.window_id) : 0
				_ = hid_post_mouse_locked(info.pid, info.window_id, 0.25, 0.30, false, false, info.is_chromium, nil, 0)
				_, _ = damage_settle_wait(info.window_id, dmg_click, 220, 220)
				ebuf = {}
				g2 := coord_pid_lock(info.pid)
				rc = cua_hal_ax_invoke_menu(info.pid, cpath, &ebuf[0], i32(len(ebuf)))
				coord_pid_unlock(g2)
				if rc == CUA_ACT_OK_VERIFIED || rc == CUA_ACT_OK_UNVERIFIED {
					return true, "", "ax_menu_primed_click", true
				}
				err_s = cstr_buf_to_string(ebuf[:])
			}
		}
		return false, strings.clone(err_s, context.temp_allocator), "ax_menu", false

	case Act_Upload:
		if len(a.paths) == 0 do return false, "upload requires paths", "", false
		// If the target is a standard app window (e.g. Apple Mail Compose, Notes, Messages) rather
		// than an open NSOpenPanel/NSSavePanel sheet, paste file URLs directly in the background
		// via NSPasteboard + Cmd+V (zero OS dialog, zero focus steal, preserves user clipboard!).
		tl := strings.to_lower(info.title, context.temp_allocator)
		is_sheet := info.layer > 0 || tl == "open" || tl == "save" || strings.contains(tl, "choose") || strings.contains(tl, "select file")
		if !is_sheet {
			if target_node != nil {
				// Click target_node in background (primes WebKit/AppKit first responder, e.g. Mail "message body").
				if target_node.bounds.w > 0 && target_node.bounds.h > 0 {
					_ = hid_post_mouse_locked(info.pid, info.window_id, tx, ty, false, false, info.is_chromium, nil, 0)
					time.sleep(35 * time.Millisecond)
				} else if !(.Ocr_Derived in target_node.flags) && target_node.native_id > 0 {
					g := coord_pid_lock(info.pid)
					_ = cua_hal_ax_insert_text(info.pid, info.window_id, target_node.native_id, "", 1, nil, 0)
					coord_pid_unlock(g)
					time.sleep(30 * time.Millisecond)
				}
			}
			cpaths := make([]cstring, len(a.paths), context.temp_allocator)
			for p, i in a.paths do cpaths[i] = strings.clone_to_cstring(p, context.temp_allocator)
			if hid_paste_files_locked(info.pid, info.window_id, &cpaths[0], i32(len(cpaths)), phys_keys) {
				return true, "", "macos_paste_files", false
			}
		}
		// Fallback: 1-step macOS NSOpenPanel / NSSavePanel sheet handler: Cmd+Shift+G -> path -> Return -> Return.
		_ = hid_post_key_locked(info.pid, info.window_id, "g", 9, phys_keys, nil, 0)
		time.sleep(120 * time.Millisecond)
		ok_p := hid_post_text_locked(info.pid, info.window_id, strings.clone_to_cstring(a.paths[0], context.temp_allocator), phys_keys, &mbuf[0], i32(len(mbuf)))
		if !ok_p do return false, "could not type path into file sheet", "macos_file_sheet", false
		time.sleep(80 * time.Millisecond)
		_ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
		time.sleep(150 * time.Millisecond)
		_ = hid_post_key_locked(info.pid, info.window_id, "Enter", 0, phys_keys, nil, 0)
		return true, "", "macos_file_sheet", false

	case Act_Wait_Idle, Act_Dialog, Act_Rewind, Act_Mute, Act_Watch, Act_Stream:
		return true, "", "", false
	}
	return false, "unsupported action", "", false
}

action_name :: proc(act: Action) -> string {
	switch _ in act {
	case Act_Click:     return "click"
	case Act_Fill:      return "fill"
	case Act_Key:       return "key"
	case Act_Scroll:    return "scroll"
	case Act_Swipe:     return "swipe"
	case Act_Drag:      return "drag"
	case Act_Hover:     return "hover"
	case Act_Clear:     return "clear"
	case Act_Select:    return "select"
	case Act_Scroll_To:     return "scroll_to"
	case Act_Scroll_To_Top: return "scroll_to_top"
	case Act_Harvest_List:  return "harvest_list"
	case Act_Patch_Text:    return "patch_text"
	case Act_Menu:          return "menu"
	case Act_Wait_Idle: return "wait"
	case Act_Goto:      return "goto"
	case Act_Upload:    return "upload"
	case Act_Dialog:    return "dialog"
	case Act_Rewind:    return "rewind"
	case Act_Mute:      return "mute"
	case Act_Watch:     return "watch"
	case Act_Stream:    return "stream"
	case Act_Gesture:   return "gesture"
	}
	return "action"
}

mock_exec_action :: proc(reg: ^Surface_Registry, surface_id: string, act: Action, node: ^Ui_Node) -> (bool, string) {
	m := registry_find_mock(reg, surface_id)
	if m == nil do return false, "mock surface missing"
	m.action_cnt += 1

	switch a in act {
	case Act_Fill:
		if node == nil do return false, "fill requires valid ref"
		for &mn in m.nodes {
			if mn.native_id == node.native_id {
				old := mn.value
				switch a.mode {
				case .Replace: mn.value = strings.clone(a.text)
				case .Start:   mn.value = strings.concatenate({a.text, old})
				case .Insert, .End: mn.value = strings.concatenate({old, a.text})
				}
				delete(old)
				mn.flags += {.Focused}
				return true, ""
			}
		}
		return false, "target node not found in mock"
	case Act_Clear:
		if node == nil do return false, "clear requires valid ref"
		for &mn in m.nodes {
			if mn.native_id == node.native_id {
				delete(mn.value)
				mn.value = strings.clone("")
				return true, ""
			}
		}
		return false, "target node not found in mock"
	case Act_Click:
		if node != nil {
			for &mn in m.nodes {
				if mn.native_id == node.native_id {
					if mn.role == .Checkbox || mn.role == .Switch {
						if .Checked in mn.flags {
							mn.flags -= {.Checked}
						} else {
							mn.flags += {.Checked}
						}
					} else if mn.role == .Button {
						delete(mn.value)
						mn.value = strings.clone("clicked")
					}
					return true, ""
				}
			}
		}
		return true, ""
	case Act_Scroll:
		m.scroll_y += a.dy
		return true, ""
	case Act_Scroll_To_Top:
		m.scroll_y = 0
		return true, ""
	case Act_Swipe, Act_Drag:
		m.scroll_y += 120.0
		return true, ""
	case Act_Gesture:
		if a.gesture == .Pan || a.gesture == .Swipe {
			m.scroll_y += f32(a.dy)
		}
		return true, ""
	case Act_Patch_Text:
		for &mn in m.nodes {
			if node != nil && mn.native_id != node.native_id do continue
			if node == nil && mn.role != .Text_Field && !(.Editable in mn.flags) do continue
			span := doc_surgery_find_span(mn.value, a.find_text, a.occurrence)
			if !span.found do continue
			next_val := doc_surgery_apply_span_string(mn.value, span, a.replace_text)
			delete(mn.value)
			mn.value = next_val
			mn.flags += {.Focused}
			return true, ""
		}
		return false, fmt.tprintf("patch_text: %q not found in mock document", a.find_text)
	case Act_Key, Act_Hover, Act_Select, Act_Scroll_To, Act_Harvest_List, Act_Menu, Act_Wait_Idle, Act_Goto, Act_Upload, Act_Dialog, Act_Rewind, Act_Mute, Act_Watch, Act_Stream:
		return true, ""
	}
	return true, ""
}

surface_id_prefix :: proc(surface_id: string) -> string {
	if c := strings.index_byte(surface_id, ':'); c > 0 do return surface_id[:c]
	return ""
}
