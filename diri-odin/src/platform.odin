package diri

import "core:c"
import "core:strings"
import "core:unicode/utf8"

Quad :: struct {
	x, y, w, h:                   f32,
	r, g, b, a:                   f32,
	border_r, border_g, border_b, border_a: f32,
	corner_radius:                f32,
	border_width:                 f32,
	shadow_blur:                  f32,
	kind:                         f32, // 0 = sdf rect, 1 = r8 glyph, 2 = sdf shadow
	u0, v0, u1, v1:               f32,
	clip_x, clip_y, clip_w, clip_h: f32,
	// Scroll-edge alpha mask (scroll_fade.odin): band y0..y1, ramp size, packed edge strengths.
	fade_y0, fade_y1, fade_size, fade_ab: f32,
}

Event_Kind :: enum i32 {
	None       = 0,
	Mouse_Move = 1,
	Mouse_Down = 2,
	Mouse_Up   = 3,
	Scroll     = 4,
	Key_Down   = 5,
	Text       = 6,
	IME_Marked       = 7,
	Resize           = 8,
	Right_Mouse_Down = 9,
	Drag_Update      = 10,
	Drag_Leave       = 11,
	Drop_Files       = 12,
	Notify_Open      = 13, // text = thread id of a clicked system notification
	Middle_Click     = 14, // middle button pressed and released in place
	Magnify          = 15, // trackpad pinch: dx = magnification, key = phase bits (canvas.odin)
	Key_Up           = 16, // a shortcut's key let go (down with ⌘ or Ctrl): key and mods (launch_ring.odin)
}

// .phase on a .Key_Down (platform.h DIRI_KEY_PHASE_*). 0: no release will follow (a menu item clicked).
KEY_PHASE_HELD :: i32(1)
KEY_PHASE_REPEAT :: i32(2)
KEY_PHASE_MOD_RELEASE :: i32(4) // .Key_Up with key = .Unknown when Ctrl is released (mru_switcher.odin)

Key_Code :: enum i32 {
	Unknown   = 0,
	Escape    = 1,
	Enter     = 2,
	Tab       = 3,
	Backspace = 4,
	Delete    = 5,
	Left      = 6,
	Right     = 7,
	Up        = 8,
	Down      = 9,
	Home      = 10,
	End       = 11,
	Space     = 12,
	A         = 13,
	K         = 14,
	L         = 15,
	N         = 16,
	Comma     = 17,
	B         = 18,
	Slash     = 19,
	Backslash = 20,
	C         = 21,
	T         = 22,
	W         = 23,
	Z         = 24,
	Num_1     = 25,
	Num_2     = 26,
	Num_3     = 27,
	Num_4     = 28,
	Num_5     = 29,
	Num_6     = 30,
	Num_7     = 31,
	Num_8     = 32,
	Num_9     = 33,
	LBracket  = 34,
	RBracket  = 35,
	V         = 36,
	J         = 37,
	X         = 38,
	Equal     = 39,
	Minus     = 40,
	Num_0     = 41,
	P         = 42,
	D         = 43,
	Page_Up   = 45,
	Page_Down = 46,
	R         = 47,
	F         = 48,
	G         = 49,
	S         = 50,
	Menu_Welcome = 44, // Help › Welcome to Diri
	Menu_Whats_New = 51, // Help › What's New (whats_new.odin)
	Period = 52,
}

MOD_SHIFT :: u32(1)
MOD_CTRL  :: u32(2)
MOD_ALT   :: u32(4)
MOD_CMD   :: u32(8)

Diri_Hz_Probe :: struct {
	buf: [4]f32,
	n:   i32,
}

Font_Style :: enum i32 {
	Regular     = 0,
	Medium      = 1,
	Semibold    = 2,
	Mono        = 3,
	Italic      = 4,
	Bold_Italic = 5,
	Math_Roman  = 6,
	Math_Italic = 7,
	Bold        = 8,
	Tabular     = 9,
	Terminal    = 10,
	Title       = 11, // a window's title: bold, in the skin's own title family if it has one
}

Cursor_Kind :: enum i32 {
	Arrow     = 0,
	Pointer   = 1,
	IBeam     = 2,
	EW_Resize = 3,
	NS_Resize = 4,
}

Event :: struct {
	kind:     Event_Kind,
	x, y:     f32,
	dx, dy:   f32,
	key:      Key_Code,
	mods:     u32,
	text:     [64]u8,
	text_len: i32,
	phase:    i32, // .Scroll gesture phase (Scroll_Phase, sidebar_swipe.odin), 0 = unknown; KEY_PHASE_* on keys and text
	timestamp_s: f64, // when it happened, on the frame clock (frame_clock.odin: event_time); 0 = unknown
}

Glyph :: struct {
	u0, v0, u1, v1:       f32,
	w, h:                 f32,
	bearing_x, bearing_y: f32,
	advance:              f32,
}

Shaped_Glyph :: struct {
	u0, v0, u1, v1: f32,
	x, y, w, h:     f32,
}

Metrics :: struct {
	frame_ms:           f32,
	input_to_submit_ms: f32,
	rss_mb:             f32,
	quad_count:         u32,
	atlas_glyphs:       u32,
	first_frame_ms:     f32,
}

Screen_Rect :: struct {
	x, y, w, h: f32,
}

Agy_Conv_Record :: struct {
	conversation_id:    [64]u8,
	title:              [160]u8,
	workspace_uris:     [512]u8,
	first_user:         [320]u8,
	last_modified_unix: i64,
}

Void_Fn :: #type proc "c" (ctx: rawptr)

Webhook_Request :: struct {
	method:           cstring,
	path:             cstring,
	headers_flat:     [^]u8,
	headers_flat_len: i32,
	body:             [^]u8,
	body_len:         i32,
}

Webhook_Response :: struct {
	status_code: i32,
	body:        [4096]u8,
	body_len:    i32,
}

Webhook_Handler_Fn :: #type proc "c" (req: ^Webhook_Request, resp: ^Webhook_Response, ctx: rawptr)

Frame_Fn :: #type proc "c" (
	events: [^]Event,
	event_count: i32,
	width, height, dt: f32,
	out_quads: [^]Quad,
	max_quads: i32,
	out_quad_count: ^i32,
	out_bg_rgba: ^[4]f32,
	out_dark_chrome: ^bool,
	out_ime_rect: ^[4]f32,
) -> bool

// The native half of the app, behind the calls below: platform_macos.m and the *_bridge.m files on
// macOS, src/plat/ (with daemon_posix.c or daemon_win32.c) on Linux and Windows.
// Platform features. Where false, the control isn't drawn (src/plat/plat_stubs.c has the stubs).
HAS_BROWSER         :: ODIN_OS == .Darwin
HAS_PHONE_PANE      :: ODIN_OS == .Darwin // native Phone pane (iOS Simulator + iPhone Mirroring)
HAS_DEVICE_HUB_MUTE :: ODIN_OS == .Darwin // mute mirrored iPhone audio (Device Hub)
HAS_VOICE           :: ODIN_OS == .Darwin // dictation, and replies read aloud
HAS_COMPUTER_USE    :: ODIN_OS == .Darwin || ODIN_OS == .Linux || ODIN_OS == .Windows
HAS_PHONE           :: ODIN_OS == .Darwin // the pairing code
HAS_UPDATES      :: ODIN_OS == .Darwin
HAS_LOGIN_ITEMS  :: ODIN_OS == .Darwin
HAS_WAKE         :: ODIN_OS == .Darwin // a schedule can wake the machine
HAS_KEEP_AWAKE   :: ODIN_OS == .Darwin || ODIN_OS == .Windows // hold off sleep while agents work (keep_awake.odin)
HAS_SOUNDS       :: ODIN_OS == .Darwin
HAS_SLACK        :: ODIN_OS == .Darwin
HAS_COPY_PICTURE :: ODIN_OS == .Darwin || ODIN_OS == .Linux // a picture itself to the clipboard
HAS_CRASHES      :: ODIN_OS == .Darwin || ODIN_OS == .Linux // crash_capture.m, plat/plat_crash.c
OS_NAME          :: "macos" when ODIN_OS == .Darwin else "windows" when ODIN_OS == .Windows else "linux" // in what is sent (analytics.odin, crash_reports.odin)

TEST_TMP :: "/private/tmp" when ODIN_OS == .Darwin else "/tmp" // short enough for socket paths
HAS_DIRI1        :: ODIN_OS == .Darwin // Diri 1.0's sessions to bring over

// What this computer is called in sentences.
MACHINE_EN :: "Mac" when ODIN_OS == .Darwin else "computer"
MACHINE_ES :: "Mac" when ODIN_OS == .Darwin else "equipo"
MACHINE_ZH :: "这台 Mac" when ODIN_OS == .Darwin else "这台电脑"
MACHINE_JA :: "この Mac" when ODIN_OS == .Darwin else "このコンピューター"
MACHINE_KO :: "이 Mac" when ODIN_OS == .Darwin else "이 컴퓨터"
FILES_APP  :: "Finder" when ODIN_OS == .Darwin else "File Explorer" when ODIN_OS == .Windows else "Files"

NATIVE_PLATFORM :: ODIN_OS == .Darwin || ODIN_OS == .Linux || ODIN_OS == .Windows
PLATFORM_LIB :: "platform_windows.lib" when ODIN_OS == .Windows else "platform_linux.a" when ODIN_OS == .Linux else "platform_macos.a"

// Calls macOS has in its system libraries. Elsewhere the platform library has the few of them that
// other systems lack (src/plat/plat_compat.c), next to what it shares with libc.
SYSTEM_LIB :: "system:System" when ODIN_OS == .Darwin else PLATFORM_LIB

when ODIN_OS == .Linux {
	foreign import media_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign media_lib {
		diri_os_video_plays :: proc() -> bool --- // plat_media.c: ffmpeg is installed
	}
}

// Use the modifiers captured at click time, even if Command is released before the frame runs.
link_opens_in_background :: proc(mods: u32) -> bool {
	return ODIN_OS == .Darwin && (mods & MOD_CMD) != 0
}

// Tests read the address a click would have opened here; nothing opens on the developer's Mac.
g_test_opened_link: struct {
	buf: [1024]u8,
	n:   int,
}

open_clicked_link :: proc(url: string, mods: u32) {
	when ODIN_TEST {
		g_test_opened_link.n = copy(g_test_opened_link.buf[:], url)
		return
	}
	c_url := strings.clone_to_cstring(url, context.temp_allocator)
	when ODIN_OS == .Darwin {
		if link_opens_in_background(mods) {
			diri_os_open_url_background(c_url)
			return
		}
	}
	diri_os_open_url(c_url)
}

when NATIVE_PLATFORM {
	foreign import platform_lib { PLATFORM_LIB }
	when ODIN_OS != .Windows {
		foreign platform_lib {
			diri_proc_spawn_in_project :: proc "c" (argv: [^]cstring, cwd: cstring, pid, in_fd, out_fd, err_fd: ^i32) -> i32 ---
		}
	}
	when ODIN_OS == .Darwin {
		@(require) foreign import coreaudio_framework "system:CoreAudio.framework"
		foreign platform_lib {
			// The window's view with no window: its event queue and its frame, for frame_clock_tests.odin.
			diri_os_test_view_open        :: proc(w, h: f32) -> bool ---
			diri_os_test_view_close       :: proc() ---
			diri_os_test_view_push        :: proc(kind: i32) ---
			diri_os_test_view_frame       :: proc(fn: proc "c" (events: [^]Event, n: i32, dt: f32) -> bool) -> i32 ---
			diri_os_test_view_wants_frame :: proc() -> bool ---
			diri_os_test_media_drag       :: proc(x, y: f32, out: ^Drop_Payload) -> bool ---
			diri_os_test_swallowed_key :: proc(key_code: u16, chars, source, composing: cstring) -> i32 ---
			diri_os_open_url_background :: proc "c" (url: cstring) ---
			diri_os_fonts_held         :: proc "c" () -> i32 --- // the last three: tests and benches
			diri_os_run_kept           :: proc "c" (utf8: [^]u8, len: i32, size_pt: f32, style: i32) -> bool ---
			diri_os_glyphs_ahead_count :: proc "c" () -> i32 ---
		}
	}
	@(default_calling_convention = "c")
	foreign platform_lib {
		diri_os_run        :: proc(title: cstring, width, height: i32, frame_fn: Frame_Fn) ---
		diri_os_warm_gfx   :: proc() --- // Windows only: starts making the graphics device on its own thread
		diri_os_shape_text :: proc(utf8: rawptr, utf8_len: i32, size_pt: f32, font_style: i32, origin_x: f32, out_glyphs: [^]Shaped_Glyph, max_glyphs: i32, out_width: ^f32) -> i32 ---
		diri_os_line_height :: proc(size_pt: f32, font_style: i32) -> f32 ---
		diri_os_set_terminal_font :: proc(family: cstring) ---
		diri_os_set_code_font :: proc(family: cstring) ---
		diri_os_set_ui_font :: proc(family: cstring) ---
		diri_os_add_ui_font :: proc(data: rawptr, len: i32) -> bool ---
		diri_os_set_custom_traffic_lights :: proc(custom: bool) ---
		diri_os_set_hide_traffic_lights   :: proc(hide: bool) ---
		diri_os_window_caption_action     :: proc(action: i32) ---
		diri_os_list_fonts :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_get_metrics :: proc(out: ^Metrics) ---
		diri_os_set_cursor  :: proc(cursor_kind: i32) ---
		diri_os_device_name :: proc(out_buf: [^]u8, buf_cap: i32) -> i32 ---
		diri_os_agent_logo       :: proc(logo_id: i32, size_pt: f32, out_glyph: ^Glyph) -> bool ---
		diri_os_ui_icon          :: proc(icon_id: i32, size_pt: f32, out_glyph: ^Glyph) -> bool ---
		diri_os_titlebar_center_y      :: proc() -> f32 ---
		diri_os_set_ui_zoom            :: proc(zoom: f32) ---
		diri_os_menu_set_key           :: proc(key: i32, mods: u32, equiv: cstring, equiv_mods: u32, as_made: bool) --- // keybindings.odin
		diri_os_get_ui_zoom            :: proc() -> f32 ---
		diri_os_first_frame_ms         :: proc() -> f32 ---
		diri_os_begin_titlebar_drag    :: proc() ---
		diri_os_set_after_first_frame_cb :: proc(cb: Void_Fn, ctx: rawptr) ---
		diri_os_set_will_quit_fn :: proc(cb: Void_Fn) ---
		diri_os_glyphs_ahead :: proc() --- // draws the glyphs width_warm found, between frames
		diri_os_width_warm  :: proc(utf8: [^]u8, len: i32, size_pt: f32, style: i32, glyphs: bool) -> bool --- // width_warm.odin
		diri_os_widths_load :: proc(path: cstring) -> i32 ---
		diri_os_widths_save :: proc(path: cstring, min_new: i32) -> bool ---
		diri_os_dispatch_async_bg      :: proc(bg_fn, main_done_fn: Void_Fn, ctx: rawptr) ---
		diri_os_dispatch_async_low     :: proc(bg_fn, main_done_fn: Void_Fn, ctx: rawptr) ---
		diri_os_request_render         :: proc() ---
		diri_os_request_render_after   :: proc(delay_ms: f64) ---
		diri_os_window_is_key          :: proc() -> bool ---
		diri_os_scroller_overlay       :: proc() -> bool ---
		diri_clamp_window_frame        :: proc(desired: Screen_Rect, screens: [^]Screen_Rect, screen_count: i32, min_w, min_h: f32) -> Screen_Rect ---
		diri_parse_window_frame_json   :: proc(json: cstring, out_rect: ^Screen_Rect, out_zoomed, out_fullscreen: ^bool) -> bool ---
		diri_format_window_frame_json  :: proc(rect: Screen_Rect, zoomed, fullscreen: bool, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_watch_fd               :: proc(fd: i32) ---
		diri_os_watch_extra_fd   :: proc(fd: i32) ---
		diri_os_unwatch_extra_fd :: proc(fd: i32) ---
		diri_os_fd_take          :: proc(fd: i32, out: [^]u8, cap: i32) -> i32 ---
		diri_os_fd_watch_pump    :: proc(fd: i32) -> i32 ---
		diri_os_fd_pending       :: proc(fd: i32) -> i32 ---
		diri_os_fd_ready         :: proc(fd: i32) -> bool --- // buffered output or EOF
		diri_os_request_term_pump_after :: proc(delay_ms: f64) --- // term_pump.odin
		diri_os_fd_write         :: proc(fd: i32, buf: [^]u8, n: i32) -> i32 ---
		diri_os_fd_watches_rearm :: proc() ---
		diri_os_set_anim_fps     :: proc(fps: i32) ---
		diri_os_anim_fps         :: proc() -> i32 ---
		diri_os_set_pump_fn      :: proc(fn: proc "c" () -> bool) ---
		diri_os_set_term_pump_fn      :: proc(fn: proc "c" () -> bool) ---
		// The welcome's closing wave (wave.odin, wave_bridge.m)
		diri_os_ribbon_fx_prepare :: proc() ---
		diri_os_ribbon_fx        :: proc(f: ^Ribbon_Fx) ---
		diri_os_ribbon_fx_release :: proc() ---
		diri_os_wave_prepare     :: proc() ---
		diri_os_wave_frame       :: proc(f: ^Wave_Frame) ---
		diri_os_wave_release     :: proc() ---
		diri_os_wave_drop        :: proc() ---
		diri_os_wave_lost        :: proc() -> bool ---
		diri_os_wave_bytes       :: proc() -> i32 ---
		diri_os_headless_keep_alpha :: proc(on: bool) ---
		diri_os_headless_frame_gpu_ms :: proc(quad_count: i32, logical_w, logical_h: f32, bg: ^[4]f32) -> f64 ---
		diri_os_window_corner    :: proc() -> f32 ---
		diri_os_marks_supported  :: proc() -> bool ---
		diri_os_media_time       :: proc() -> f64 ---
		diri_os_frame_time       :: proc() -> f64 ---
		diri_os_pixel_scale      :: proc() -> f32 ---
		diri_os_atlas_gen        :: proc() -> u32 ---
		diri_os_headless_images_async :: proc() ---
		diri_os_headless_images_hold  :: proc(on: bool) --- // images stay "loading" until it is off again
		diri_os_headless_images_arrive :: proc() -> bool --- // while held: one of them loads; false when none is waiting
		diri_os_headless_gpu_ms  :: proc(quad_count: i32, logical_w, logical_h, sx, sy, sw, sh: f32, reps: i32) -> f64 ---
		diri_os_over_pages_set   :: proc(rects: ^Rect, spans: ^[2]i32, n: i32) --- // over_pages.odin
		diri_os_marks_set        :: proc(marks: [^]Ca_Mark_Out, n: i32) ---
		diri_os_sprites_set :: proc(sprites: [^]Ca_Sprite_Out, n: i32) --- // ca_sprites.odin
		diri_os_sprites_count :: proc() -> i32 ---
		diri_os_film_ready :: proc(look: u64) -> bool --- // ca_film.odin
		diri_os_film_make :: proc(look: u64, quads: [^]Quad, n, w, h, steps: i32) -> bool ---
		diri_os_films_set :: proc(films: [^]Film_Out, n: i32) ---
		diri_os_marks_test_attach :: proc(w, h: f32) ---
		diri_os_marks_frames     :: proc(out_xywh: [^]f32, out_keys: [^]u64, cap: i32, out_builds: ^i32) -> i32 ---
		diri_pacing_link_fps       :: proc(needs_frame, want_anim: bool, anim_fps, display_fps: i32, ms_since_input: f64) -> i32 ---
		diri_pacing_on_tick        :: proc(needs_frame, want_anim: bool, anim_fps, display_fps: i32, ms_since_frame: f64) -> i32 ---
		diri_pacing_dt             :: proc(since_s: f64, was_animating: bool, display_fps: i32) -> f32 ---
		diri_pacing_probe_hz       :: proc(p: ^Diri_Hz_Probe, interval_ms: f32, current_hz: i32) -> i32 ---
		diri_evq_new               :: proc() -> rawptr ---
		diri_evq_push              :: proc(q: rawptr, kind: i32) -> ^Event ---
		diri_evq_take              :: proc(q: rawptr, n: ^i32) -> [^]Event ---
		diri_evq_free              :: proc(q: rawptr) ---
		diri_pacing_drain          :: proc(wait_ms, work_ms, vsync_ms, ms_since_drain: f64) -> bool ---
		diri_pacing_input_delay_ms :: proc(link_fps: i32, link_running: bool, display_fps: i32, ms_since_frame: f64) -> f64 ---
		diri_pacing_wake_immediate :: proc(link_running: bool, display_fps: i32, ms_since_frame: f64) -> bool ---
		diri_os_open_url         :: proc(url: cstring) ---
		diri_os_default_browser_name :: proc(out_buf: [^]u8, cap: i32) -> i32 --- // 0 = not known
		diri_os_clipboard_use_private :: proc(on: bool) ---
		diri_os_clipboard_has_content :: proc() -> bool ---
		diri_os_popup_edit_menu  :: proc(x, y: f32, flags: i32) ---
		diri_key_equivalent_route :: proc(key: i32, mods: u32, ch: u32, web_focused: bool) -> i32 ---
		diri_os_clipboard_set    :: proc(utf8: rawptr, len: i32) ---
		diri_os_clipboard_set_rich :: proc(utf8: rawptr, len: i32, html: rawptr, html_len: i32) --- // words_copy.odin; the text alone on Linux and Windows
		diri_os_clipboard_set_picture :: proc(path: cstring) -> bool --- // file_open.odin; false on Windows
		diri_os_clipboard_text_len :: proc() -> i32 ---
		diri_os_clipboard_get    :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_clipboard_extract_files :: proc(save_dir: cstring, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_clipboard_change     :: proc() -> i64 --- // clip_peek.odin, inline_images.odin
		diri_os_clipboard_peek_begin :: proc() -> bool ---
		diri_os_clipboard_peek_end   :: proc() ---
		diri_os_clipboard_peek_tex   :: proc(aspect, u0, v0, u1, v1: ^f32) -> i32 ---
		diri_os_take_dropped_path       :: proc(idx: i32, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_notify_setup            :: proc(request_auth: bool) -> bool ---
		diri_os_notify_post             :: proc(ident, thread_id, title, body: cstring) ---
		diri_os_notify_remove           :: proc(ident: cstring) ---
		diri_os_notify_request_auth     :: proc() ---
		diri_os_notify_refresh_status   :: proc() ---
		diri_os_notify_auth_status      :: proc() -> i32 ---
		diri_os_notify_sound_muted_by_system :: proc() -> bool ---
		diri_os_open_notification_settings :: proc() ---
		diri_os_open_privacy_settings   :: proc(which: i32) ---
		diri_os_activate_app            :: proc() ---
		diri_os_allow_computer_use      :: proc(which: i32) ---
		diri_os_set_bundle_audio_muted  :: proc(bundle_id: cstring, muted: bool, err_buf: [^]u8, err_cap: i32) -> bool ---
		diri_os_is_bundle_audio_muted   :: proc(bundle_id: cstring) -> bool ---
		diri_os_bundle_location_kind    :: proc() -> i32 ---
		diri_os_move_to_applications    :: proc(err_buf: [^]u8, cap: i32) -> bool ---
		diri_os_play_sound              :: proc(name: cstring) ---
		diri_os_play_alert_sound        :: proc() ---
		diri_os_alert_pcm_play          :: proc(samples: [^]f32, frames: i32, rate: f64, volume: f32) -> bool ---
		diri_os_set_dock_badge          :: proc(count: i32) ---
		diri_os_app_is_active           :: proc() -> bool ---
		diri_os_window_is_shown         :: proc() -> bool ---
		diri_os_window_is_seen          :: proc() -> bool ---
		diri_os_request_attention       :: proc() ---
		diri_os_clear_dropped_paths     :: proc() ---
		diri_os_pick_files              :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_probe_path              :: proc(path: cstring) -> i32 ---
		diri_os_pick_folder      :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_pick_folder_from :: proc(start: cstring, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_save_file        :: proc(default_name, ext: cstring, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_pick_file        :: proc(ext: cstring, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_local_day_start_unix :: proc() -> i64 ---
		diri_os_agy_load_conversations :: proc(db_path: cstring, out_items: [^]Agy_Conv_Record, max_items: i32) -> i32 ---
		diri_os_image_gen     :: proc() -> u32 --- // changes whenever an image finishes loading
		diri_os_img_atlas_size :: proc() -> i32 --- // the image texture's side in pixels, 0 before the first image
		diri_os_image_slot    :: proc(url: cstring, out_w, out_h, out_u0, out_v0, out_u1, out_v1: ^f32) -> i32 ---
		diri_os_zoom_image    :: proc(path: cstring, out_w, out_h: ^f32) -> i32 --- // attachment_zoom.odin; nil releases
		diri_os_image_frames      :: proc(path: cstring, out_delays_ms: [^]f32, cap: i32) -> i32 --- // whats_new.odin: 1 = still, 0 = not known yet
		diri_os_image_show_frame  :: proc(path: cstring, idx: i32) -> i32 --- // the frame in the atlas now
		diri_os_image_update_rgba :: proc(key: cstring, rgba: [^]u8, w, h: i32, out_u0, out_v0, out_u1, out_v1: ^f32) -> i32 ---

		// Native Phone pane bridge (phone_pane_bridge.m)
		diri_os_phone_list_windows   :: proc(out_json: [^]u8, cap: i32) -> i32 ---
		diri_os_phone_capture_window :: proc(wid: u32, crop_x, crop_y, crop_w, crop_h: f32, out_rgba: [^]u8, max_bytes: i32, out_w, out_h: ^i32, prev_hash: u64, out_hash: ^u64) -> i32 ---
		diri_os_phone_decode_bytes   :: proc(bytes: [^]u8, byte_len: i32, out_rgba: [^]u8, max_bytes: i32, out_w, out_h: ^i32, prev_hash: u64, out_hash: ^u64) -> i32 ---
		diri_os_phone_save_crop_png  :: proc(rgba: [^]u8, w, h: i32, nx, ny, nw, nh: f32, out_path: cstring) -> bool ---
		diri_os_phone_post_click     :: proc(wid: u32, wx_norm, wy_norm: f32) -> bool ---
		diri_os_phone_post_swipe     :: proc(wid: u32, x0_norm, y0_norm, x1_norm, y1_norm: f32, duration_ms: i32) -> bool ---
		diri_os_phone_post_text      :: proc(wid: u32, utf8: cstring) -> bool ---
		diri_os_phone_post_shortcut  :: proc(wid: u32, keycode: u16, mod_flags: u32) -> bool ---

		// Window screenshot Accessibility element tree bridge (window_ax_bridge.m)
		diri_os_capture_window_ax    :: proc(wid: u32, pid, img_w, img_h: i32, crop_x, crop_y, crop_w, crop_h: f32, out_json: [^]u8, cap: i32) -> i32 ---

		// Native AVPlayer -> Metal video bridge (video_bridge.m)
		diri_os_video_open        :: proc(path: cstring) -> bool ---
		diri_os_video_close       :: proc() ---
		diri_os_video_frames      :: proc() -> u32 --- // shown so far, for tests
		diri_os_video_length_ms   :: proc(path: cstring) -> f64 --- // 0 until its poster has been read
		diri_os_video_set_playing :: proc(playing: bool) ---
		diri_os_video_seek_ms     :: proc(ms: f64) ---
		diri_os_video_set_rate    :: proc(rate: f32) ---
		diri_os_video_set_muted   :: proc(muted: bool) ---
		diri_os_video_poll        :: proc(out_time_ms, out_dur_ms: ^f64, out_w, out_h: ^f32, out_playing: ^bool) -> bool ---

		// Audio files (audio_bridge.m; Linux: plat_media.c), for audio_player.odin
		diri_os_afile_open        :: proc(path: cstring) -> bool ---
		diri_os_afile_close       :: proc() ---
		diri_os_afile_play        :: proc(on: bool) ---
		diri_os_afile_seek_ms     :: proc(ms: f64) ---
		diri_os_afile_poll        :: proc(at_ms, dur_ms: ^f64, playing, ended, failed: ^bool) --- // failed: nothing was heard, and it stands where it began
		diri_os_afile_id          :: proc(path: cstring) -> u64 --- // another one once the file was written again; 0: no file
		diri_os_afile_wave        :: proc(path: cstring, out: [^]u8, ms: ^f64) -> i32 --- // 1 there, 0 being read, -1 none (plat/audio_wave.h)
		diri_os_reveal_in_finder  :: proc(path: cstring) ---

		// macOS Sparkle 2 dynamic updater bridge + Appcast fallback
		diri_os_updater_init              :: proc() ---
		diri_os_updater_has_sparkle       :: proc() -> bool ---
		diri_os_updater_check_for_updates :: proc() ---
		diri_os_updater_install_available :: proc() ---
		diri_os_updater_state             :: proc(out_buf: [^]u8, cap: i32) -> i32 --- // Updater_Status
		diri_os_updater_take_about        :: proc() -> bool --- // app menu › Check for Updates…
		diri_os_updater_auto_checks       :: proc() -> bool --- // update_poll.odin
		diri_os_updater_check_in_background :: proc() -> bool --- // update_poll.odin
		diri_os_updater_fetch_appcast     :: proc(url: cstring, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_app_version               :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_app_build                 :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_app_build_label           :: proc(out_buf: [^]u8, cap: i32) -> i32 ---

		// Links and files to open, login items, other copies of Diri (integration_bridge.m)
		diri_os_take_open                 :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_show_notice               :: proc(title, body: cstring) ---
		diri_os_login_item_status         :: proc(plist: cstring) -> i32 ---
		diri_os_login_item_set            :: proc(plist: cstring, on: bool, err: [^]u8, err_cap: i32) -> i32 ---
		diri_os_login_items_open_settings :: proc() ---
		diri_bundle_string                :: proc(app_path, key: cstring, out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_quit                      :: proc() ---
		diri_os_main_bundle               :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_other_copy                :: proc(bundle_id, exe_name: cstring, action: i32) -> bool ---

		// Native macOS WKWebView Browser preview bridge
		diri_os_browser_create          :: proc(initial_url: cstring) -> i32 ---
		diri_os_browser_destroy         :: proc(slot: i32) ---
		diri_os_browser_navigate        :: proc(slot: i32, url: cstring) ---
		diri_os_browser_reload          :: proc(slot: i32) ---
		diri_os_browser_stop            :: proc(slot: i32) ---
		diri_os_browser_take_link       :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_focus_take              :: proc() ---
		diri_os_focus_return            :: proc() ---
		diri_os_browser_focused_slot    :: proc() -> i32 ---
		diri_os_browser_blur            :: proc() ---
		diri_os_browser_go_back         :: proc(slot: i32) ---
		diri_os_browser_go_forward      :: proc(slot: i32) ---
		diri_os_browser_set_frame       :: proc(slot: i32, x, y, w, h: f32, visible: bool) ---
		diri_os_browser_set_corners     :: proc(slot: i32, radius: f32, left, right: bool) ---
		diri_os_browser_hide_all        :: proc() ---
		diri_os_browser_hide_all_except :: proc(a, b, c, d: i32) ---
		diri_os_browser_obscure         :: proc(slot: i32) -> i32 ---
		diri_os_set_seams               :: proc(rects: [^]f32, count: i32) --- // x, y, w, h, 1 = drags up and down
		diri_os_browser_get_state       :: proc(slot: i32, out_state: ^Browser_Native_State) -> bool ---
		diri_os_browser_read_page       :: proc(slot: i32) -> bool --- // side_panes.odin: selection + visible text, async
		diri_os_browser_page_poll       :: proc(slot: i32, out_buf: [^]u8, cap: i32) -> i32 --- // -1 while reading
		// Marking up a page (browser_annotate.odin). x, y, w, h: points in the page.
		diri_os_browser_annot_begin     :: proc(slot: i32) -> bool ---
		diri_os_browser_annot_end       :: proc(slot: i32) ---
		diri_os_browser_annot_hit       :: proc(slot: i32, x, y: f32) -> bool --- // the element there, async
		diri_os_browser_annot_hit_poll  :: proc(slot: i32, out_buf: [^]u8, cap: i32) -> i32 --- // -1 while asking
		diri_os_browser_annot_save      :: proc(slot: i32, w, h: f32, crop: ^[4]f32, marks: [^]Annot_Mark, n: i32, pts: [^][2]f32, npts: i32, text: [^]u8, ntext: i32, dir: cstring) -> bool ---
		diri_os_browser_annot_save_poll :: proc(out_buf: [^]u8, cap: i32) -> i32 --- // -1 while saving
		diri_os_browser_annot_compose_file :: proc(src, dst: cstring, w, h: f32, crop: ^[4]f32, marks: [^]Annot_Mark, n: i32, pts: [^][2]f32, npts: i32, text: [^]u8, ntext: i32) -> bool --- // tests
		// browser_cookies.odin
		diri_os_browser_set_ephemeral   :: proc(on: bool) ---
		diri_os_browser_cookie_set      :: proc(domain: [^]u8, domain_n: i32, path: [^]u8, path_n: i32, name: [^]u8, name_n: i32, value: [^]u8, value_n: i32, expires: i64, secure, http_only: bool) -> bool ---

		// Native macOS Voice Bridge (AVSpeechSynthesizer TTS + PCM neural TTS + SFSpeechRecognizer STT)
		diri_os_tts_speak               :: proc(utf8: cstring, rate: f32) ---
		diri_os_tts_enqueue             :: proc(utf8: cstring, rate: f32) ---
		diri_os_tts_speak_with_voice    :: proc(utf8: cstring, rate: f32, voice_id: cstring) ---
		diri_os_tts_pcm_play            :: proc(samples: [^]f32, frames: i32, sample_rate: f64, interrupt_first: bool) -> bool ---
		diri_os_tts_stop                :: proc() ---
		diri_os_tts_is_speaking         :: proc() -> bool ---
		diri_os_stt_start               :: proc() -> bool ---
		diri_os_stt_stop                :: proc() ---
		diri_os_stt_is_listening        :: proc() -> bool ---
		diri_os_stt_audio_level         :: proc() -> f32 ---
		diri_os_stt_poll_transcript     :: proc(out_buf: [^]u8, cap: i32, out_is_final: ^bool) -> i32 ---
		diri_os_stt_last_error          :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_os_voice_permission_status :: proc(out_mic_granted, out_speech_granted: ^bool) ---
		diri_os_voice_permission_states :: proc(out_mic, out_speech: ^i32) ---

		// POSIX detached daemon, UDS IPC, direct argv spawn, atomic persistence & TUI helpers
		diri_posix_ignore_sigpipe  :: proc() ---
		diri_posix_mkdir_0700      :: proc(path: cstring) -> i32 ---
		diri_exe_path              :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_uds_connect           :: proc(path: cstring) -> i32 ---
		diri_uds_listen            :: proc(path: cstring) -> i32 ---
		diri_uds_accept            :: proc(listen_fd: i32) -> i32 ---
		diri_fd_close              :: proc(fd: i32) ---
		diri_fd_read_nonblock      :: proc(fd: i32, buf: [^]u8, cap: i32) -> i32 ---
		diri_fd_read_stream        :: proc(fd: i32, buf: [^]u8, cap: i32, wait_ms: i32) -> i32 --- // daemon_posix.c
		diri_fd_set_blocking       :: proc(fd: i32, blocking: i32) ---
		diri_fd_write_all          :: proc(fd: i32, buf: [^]u8, len: i32) -> i32 ---
		diri_fd_poll               :: proc(fds: [^]i32, count: i32, timeout_ms: i32, out_ready: [^]u8) -> i32 ---
		diri_stdio_fd              :: proc(which: i32) -> i32 --- // 0 stdin (pollable), 1 stdout, 2 stderr; -1 none
		diri_spawn_detached_daemon :: proc(exe, log_path, sock_path, state_path, started_by: cstring) -> i32 --- // exe nil = self
		diri_log_timestamp         :: proc(buf: [^]u8, cap: i32) -> i32 --- // daemon_life.odin
		diri_log_format_time       :: proc(unix_s, off_s: i64, buf: [^]u8, cap: i32) -> i32 ---
		diri_daemon_life_arm       :: proc(marker_path: cstring, pid: i32) ---
		diri_proc_spawn_argv       :: proc(argv: [^]cstring, cwd: cstring, out_pid, out_stdout_fd, out_stderr_fd: ^i32) -> i32 ---
		diri_proc_spawn_argv_stdin :: proc(argv: [^]cstring, cwd: cstring, out_pid, out_stdin_fd, out_stdout_fd, out_stderr_fd: ^i32) -> i32 ---
		diri_proc_wait_nonblock    :: proc(pid: i32, out_exit_code: ^i32) -> i32 ---
		diri_proc_any_exited       :: proc() -> i32 ---
		diri_proc_kill_group       :: proc(pid: i32) ---
		diri_proc_stop_owned       :: proc(pid: i32) -> i32 ---
		diri_atomic_write_file     :: proc(path: cstring, data: [^]u8, len: i32) -> i32 ---
		diri_atomic_write_file_keep_prev :: proc(path: cstring, data: [^]u8, len: i32) -> i32 --- // store_file.odin
		diri_file_keep_prev        :: proc(path: cstring) --- // store_file.odin
		diri_changes_local_dir     :: proc(path: cstring) -> bool ---
		diri_file_room             :: proc(path: cstring) -> i64 --- // save_keep.odin
		diri_append_record         :: proc(fd: i32, data: [^]u8, len: i32) -> i32 --- // thread_journal.odin
		diri_append_torn           :: proc(fd: i32, on: i32) ---
		diri_proc_start_us         :: proc(pid: i32) -> i64 --- // agents_live.odin
		diri_proc_kill_group_hard  :: proc(pid: i32) ---
		diri_awake_ms              :: proc() -> i64 --- // daemon_watchdog.odin
		diri_net_route             :: proc() -> i32 --- // auto_resume.odin
		diri_net_watch             :: proc() -> i32 --- // remote_look.odin
		diri_net_addrs             :: proc(out: [^]u64, cap: i32) -> i32 ---
		diri_person_awake          :: proc() -> i32 ---
		diri_lock_file_wait        :: proc(path: cstring, wait_ms: i32) -> i32 --- // daemon_run
		diri_lock_file_try         :: proc(path: cstring) -> i32 --- // claude_refresh_lock.odin
		diri_lock_file_release     :: proc(fd: i32) --- // claude_refresh_lock.odin
		diri_unlink_file           :: proc(path: cstring) ---
		diri_now_unix              :: proc() -> i64 ---
		diri_open_append_0600      :: proc(path: cstring) -> i32 ---
		diri_local_time            :: proc(out: [^]i32) ---
		diri_os_last_frame_stats   :: proc(out: ^Frame_Stats) ---
		diri_os_headless_init      :: proc(backing_scale, ui_zoom: f32) -> bool ---
		diri_os_headless_quad_buf  :: proc(out_cap: ^i32) -> [^]Quad ---
		diri_os_headless_frame_tick :: proc() ---
		diri_os_headless_run_loop  :: proc(seconds: f64) ---
		diri_os_wake_counts        :: proc(render, after: ^i32) ---
		diri_os_footprint_mb       :: proc() -> f32 ---
		diri_os_uptime_ms          :: proc() -> f64 ---
		diri_vm_alloc              :: proc(size: uint) -> rawptr ---
		diri_vm_free               :: proc(p: rawptr, size: uint) ---
		diri_os_headless_render_png :: proc(path: cstring, quad_count: i32, logical_w, logical_h: f32, bg: [^]f32) -> bool ---
		diri_os_system_is_dark     :: proc() -> bool --- // macOS appearance, cached; changes request a frame
		diri_sleep_ms              :: proc(ms: i32) ---
		diri_term_raw_enter        :: proc() -> i32 ---
		diri_term_raw_exit         :: proc() ---
		diri_term_size             :: proc(out_cols, out_rows: ^i32) ---
		diri_pty_spawn             :: proc(argv: [^]cstring, cwd: cstring, cols, rows: i32, out_pid, out_master_fd: ^i32) -> i32 ---
		diri_pty_resize            :: proc(master_fd, cols, rows: i32) -> i32 ---
		diri_pty_fg_process_name   :: proc(master_fd: i32, out_buf: [^]u8, cap: i32) -> i32 ---

		// Reactive Event Engine Bridge (src/events_bridge.m)
		diri_crypto_hmac_sha256_hex   :: proc(secret: [^]u8, secret_len: i32, data: [^]u8, data_len: i32, out_hex65: [^]u8) ---
		diri_crypto_hmac_sha1_hex     :: proc(secret: [^]u8, secret_len: i32, data: [^]u8, data_len: i32, out_hex41: [^]u8) ---
		diri_crypto_const_eq          :: proc(a: [^]u8, a_len: i32, b: [^]u8, b_len: i32) -> bool ---
		diri_webhook_server_start     :: proc(port: i32) -> i32 ---
		diri_webhook_server_stop      :: proc() ---
		diri_webhook_server_listen_fd :: proc() -> i32 ---
		diri_webhook_server_port      :: proc() -> i32 ---
		diri_webhook_server_poll      :: proc(handler: Webhook_Handler_Fn, ctx: rawptr) -> i32 ---
		diri_slack_socket_start       :: proc(app_token, bot_token: cstring) -> bool ---
		diri_slack_socket_stop        :: proc() ---
		diri_slack_socket_poll_event  :: proc(out_buf: [^]u8, cap: i32) -> i32 ---
		diri_slack_socket_status      :: proc(out_err_buf: [^]u8, err_cap: i32) -> i32 ---
		diri_http_post_json           :: proc(url, auth_header, extra_headers: cstring, body: [^]u8, body_len: i32, out_resp: [^]u8, resp_cap: i32) -> i32 ---
		diri_http_stream              :: proc(method, url, headers: cstring, body: [^]u8, body_len: i32, idle_s: i32, on_head: Http_Head_Fn, on_chunk: Http_Chunk_Fn, ctx: rawptr) -> i32 --- // mcpx_http.odin
		// phone_posix.c, phone_bridge.m
		diri_phone_listen        :: proc(ip: u32, port: i32) -> i32 ---
		diri_phone_local_port    :: proc(fd: i32) -> i32 ---
		diri_phone_accept        :: proc(lfd: i32, peer: ^u32) -> i32 ---
		diri_phone_send_timeout  :: proc(fd: i32, ms: i32) ---
		diri_phone_shutdown      :: proc(fd: i32) ---
		diri_phone_connect_local :: proc(port: i32) -> i32 ---
		diri_phone_candidates    :: proc(out: [^]u32, cap: i32) -> i32 ---
		diri_phone_route_socket  :: proc() -> i32 ---
		diri_phone_route_drain   :: proc(fd: i32) -> i32 ---
		diri_phone_raise_nofile  :: proc(want: i32) ---
		diri_os_qr_modules       :: proc(text: [^]u8, len: i32, out: [^]u8, cap: i32) -> i32 ---
	}
}

Rect :: struct {
	x, y, w, h: f32,
}

Color :: [4]f32

rect_contains :: proc(r: Rect, px, py: f32) -> bool {
	return px >= r.x && px <= r.x + r.w && py >= r.y && py <= r.y + r.h
}

rect_inset :: proc(r: Rect, d: f32) -> Rect {
	return Rect{r.x + d, r.y + d, max(0, r.w - d * 2), max(0, r.h - d * 2)}
}

rect_scale_center :: proc(r: Rect, s: f32) -> Rect {
	nw := r.w * s
	nh := r.h * s
	return Rect{r.x + (r.w - nw) * 0.5, r.y + (r.h - nh) * 0.5, nw, nh}
}

rect_intersect :: proc(a, b: Rect) -> Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.w, b.x + b.w)
	y1 := min(a.y + a.h, b.y + b.h)
	return Rect{x0, y0, max(0, x1 - x0), max(0, y1 - y0)}
}

// Composable clip push: strictly tightens the active hardware clip rect so children can NEVER escape a parent!
// Uses negative sentinel (-1, -1) when an intersection becomes empty so offscreen scrolled elements are culled
// instead of falling through unclipped!
clip_push :: proc(dl: ^Draw_List, r: Rect) -> Rect {
	old := dl.clip
	if old.w < 0 || old.h < 0 {
		dl.clip = Rect{0, 0, -1, -1}
		return old
	}
	if old.w > 0 && old.h > 0 {
		inter := rect_intersect(old, r)
		if inter.w <= 0 || inter.h <= 0 {
			dl.clip = Rect{0, 0, -1, -1}
		} else {
			dl.clip = inter
		}
	} else {
		if r.w <= 0 || r.h <= 0 {
			dl.clip = Rect{0, 0, -1, -1}
		} else {
			dl.clip = r
		}
	}
	return old
}

rgba_hex :: proc(hex: u32, alpha: f32 = 1.0) -> Color {
	return Color{
		f32((hex >> 16) & 0xFF) / 255.0,
		f32((hex >> 8) & 0xFF) / 255.0,
		f32(hex & 0xFF) / 255.0,
		alpha,
	}
}

Draw_List :: struct {
	quads: [^]Quad,
	count: i32,
	cap:   i32,
	clip:  Rect,
	fade:  Scroll_Fade, // active scroll-edge mask, stamped like clip (scroll_fade.odin)
	ink_shadow: bool, // light words get a dark edge: the skin's ground is too light for them alone
}

INK_SHADOW :: f32(0.45)

ink_shaded :: #force_inline proc(dl: ^Draw_List, c: Color) -> bool {
	return dl.ink_shadow && min(c[0], c[1], c[2]) > 0.75
}

// That edge, and not a word: it stays dark when the word over it changes colour.
ink_is_edge :: #force_inline proc(dl: ^Draw_List, q: Quad) -> bool {
	return dl.ink_shadow && q.r + q.g + q.b == 0
}

// Counts every quad handed to the draw list and each frame's scratch memory, for tests and
// `--bench hotpath`; compiled out of the app.
DRAW_STATS :: #config(DIRI_DRAW_STATS, ODIN_TEST)
when DRAW_STATS {
	@(thread_local)
	g_draw_pushed: int
	@(thread_local)
	g_frame_temp: int
}

draw_push :: proc(dl: ^Draw_List, q: Quad) {
	when DRAW_STATS do g_draw_pushed += 1
	if dl.count >= dl.cap do return
	// Completely culled by an empty clip intersection (e.g. scrolled above header or below composer!)
	if dl.clip.w < 0 || dl.clip.h < 0 do return
	item := q
	if item.clip_w == 0 && dl.clip.w > 0 && dl.clip.h > 0 {
		// Fast CPU cull for non-shadow quads completely outside the clip rect
		if item.kind != 2 {
			if item.x + item.w < dl.clip.x || item.x > dl.clip.x + dl.clip.w ||
			   item.y + item.h < dl.clip.y || item.y > dl.clip.y + dl.clip.h {
				return
			}
		}
		item.clip_x = dl.clip.x
		item.clip_y = dl.clip.y
		item.clip_w = dl.clip.w
		item.clip_h = dl.clip.h
	}
	if item.fade_size == 0 && dl.fade.size > 0 {
		item.fade_y0, item.fade_y1, item.fade_size, item.fade_ab = dl.fade.y0, dl.fade.y1, dl.fade.size, dl.fade.ab
	}
	dl.quads[dl.count] = item
	dl.count += 1
}

// One glyph or icon, with the dark edge light ink has where the list asks for it.
draw_push_ink :: proc(dl: ^Draw_List, q: Quad) {
	if ink_shaded(dl, {q.r, q.g, q.b, q.a}) {
		u := q
		u.x, u.y = q.x + 1, q.y + 1
		u.r, u.g, u.b, u.a = 0, 0, 0, INK_SHADOW * q.a
		draw_push(dl, u)
	}
	draw_push(dl, q)
}

draw_image_rect :: proc(
	dl: ^Draw_List,
	r: Rect,
	u0, v0, u1, v1: f32,
	radius: f32 = 10.0,
	border: Color = {0, 0, 0, 0},
	border_w: f32 = 0,
	alpha: f32 = 1.0,
) {
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = alpha,
		border_r = border[0], border_g = border[1], border_b = border[2], border_a = border[3],
		corner_radius = radius,
		border_width = border_w,
		kind = 3,
		u0 = u0, v0 = v0, u1 = u1, v1 = v1,
	})
}

draw_video_rect :: proc(
	dl: ^Draw_List,
	r: Rect,
	radius: f32 = 10.0,
	border: Color = {0, 0, 0, 0},
	border_w: f32 = 0,
	alpha: f32 = 1.0,
) {
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = alpha,
		border_r = border[0], border_g = border[1], border_b = border[2], border_a = border[3],
		corner_radius = radius,
		border_width = border_w,
		kind = 12,
		u0 = 0, v0 = 0, u1 = 1, v1 = 1,
	})
}

draw_rect :: proc(
	dl: ^Draw_List,
	r: Rect,
	fill: Color,
	radius: f32 = 0,
	border: Color = {0, 0, 0, 0},
	border_w: f32 = 0,
) {
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = fill[0], g = fill[1], b = fill[2], a = fill[3],
		border_r = border[0], border_g = border[1], border_b = border[2], border_a = border[3],
		corner_radius = radius,
		border_width = border_w,
		kind = 0,
	})
}

draw_shadow :: proc(dl: ^Draw_List, r: Rect, radius: f32, blur: f32, offset_y: f32, color: Color) {
	draw_push(dl, Quad{
		x = r.x, y = r.y + offset_y, w = r.w, h = r.h,
		r = color[0], g = color[1], b = color[2], a = color[3],
		corner_radius = radius,
		shadow_blur = blur,
		kind = 2,
	})
}

// Layered true-Gaussian elevation shadow (Jakub Krehel / Apple restraint:
// whisper-soft contact shadow + gentle ambient diffuse lift, zero muddy halo!).
draw_elevated_surface :: proc(dl: ^Draw_List, r: Rect, fill: Color, radius: f32, dark: bool, elevated: bool = false) {
	if dark {
		if elevated {
			draw_shadow(dl, r, radius, 26.0, 10.0, Color{0, 0, 0, 0.42})
			draw_shadow(dl, r, radius, 5.0, 2.0, Color{0, 0, 0, 0.24})
			draw_rect(dl, r, fill, radius, Color{1, 1, 1, 0.09}, 1.0)
		} else {
			draw_shadow(dl, r, radius, 14.0, 4.0, Color{0, 0, 0, 0.22})
			draw_rect(dl, r, fill, radius, Color{1, 1, 1, 0.075}, 1.0)
		}
	} else {
		if elevated {
			draw_shadow(dl, r, radius, 24.0, 8.0, Color{0, 0, 0, 0.085})
			draw_shadow(dl, r, radius, 4.0, 1.0, Color{0, 0, 0, 0.045})
			draw_rect(dl, r, fill, radius, Color{0, 0, 0, 0.075}, 1.0)
		} else {
			draw_shadow(dl, r, radius, 12.0, 3.0, Color{0, 0, 0, 0.04})
			draw_shadow(dl, r, radius, 2.5, 1.0, Color{0, 0, 0, 0.03})
			draw_rect(dl, r, fill, radius, Color{0, 0, 0, 0.065}, 1.0)
		}
	}
}

measure_text :: proc(text: string, size_pt: f32, style: Font_Style = .Regular) -> f32 {
	if len(text) == 0 do return 0
	if inline_has_tok(text) do return inline_measure(text, size_pt, style) // an image in the text (inline_images.odin)
	w: f32 = 0
	diri_os_shape_text(raw_data(text), i32(len(text)), size_pt, i32(style), 0, nil, 0, &w)
	return w
}

draw_text :: proc(
	dl: ^Draw_List,
	text: string,
	x, baseline_y: f32,
	size_pt: f32,
	color: Color,
	style: Font_Style = .Regular,
) -> f32 {
	if len(text) == 0 do return 0
	// Outside the clip nothing of it shows: only the width matters, which needs no glyphs.
	if c := dl.clip; c.w < 0 || c.h < 0 || (c.w > 0 && c.h > 0 && (baseline_y - size_pt * 2 > c.y + c.h || baseline_y + size_pt < c.y)) do return measure_text(text, size_pt, style)
	if inline_has_tok(text) do return inline_draw(dl, text, x, baseline_y, size_pt, color, style) // inline_images.odin
	glyphs: [256]Shaped_Glyph = --- // 8 KB: clearing it cost more than a cached word
	w: f32 = 0
	n := diri_os_shape_text(raw_data(text), i32(len(text)), size_pt, i32(style), x, raw_data(glyphs[:]), len(glyphs), &w)
	if ink_shaded(dl, color) do for g in glyphs[:n] do if g.u0 >= -0.5 {
		draw_push(dl, Quad{
			x = x + g.x + 1, y = baseline_y + g.y + 1, w = g.w, h = g.h,
			a = INK_SHADOW * color[3],
			kind = 1,
			u0 = g.u0, v0 = g.v0, u1 = g.u1, v1 = g.v1,
		})
	}
	for i in 0 ..< n {
		g := glyphs[i]
		if g.u0 < -0.5 {
			// Full-color RGBA Apple Color Emoji stored in g_img_tex (`kind = 3`)!
			draw_push(dl, Quad{
				x = x + g.x, y = baseline_y + g.y, w = g.w, h = g.h,
				r = 1, g = 1, b = 1, a = color[3],
				kind = 3,
				u0 = -(g.u0 + 1.0), v0 = g.v0, u1 = g.u1, v1 = g.v1,
			})
		} else {
			draw_push(dl, Quad{
				x = x + g.x, y = baseline_y + g.y, w = g.w, h = g.h,
				r = color[0], g = color[1], b = color[2], a = color[3],
				kind = 1,
				u0 = g.u0, v0 = g.v0, u1 = g.u1, v1 = g.v1,
			})
		}
	}
	return w
}

// Optically centered baseline inside a vertical box (strictly clipped to `box` so text can NEVER overflow!).
draw_text_centered_y :: proc(
	dl: ^Draw_List,
	text: string,
	x: f32,
	box: Rect,
	size_pt: f32,
	color: Color,
	style: Font_Style = .Regular,
) -> f32 {
	old := clip_push(dl, box)
	defer dl.clip = old
	baseline := box.y + box.h * 0.5 + size_pt * 0.35
	return draw_text(dl, text, x, baseline, size_pt, color, style)
}

// Single-line text that truncates cleanly with "…" if it would exceed `max_w` (plus hardware box clip!).
draw_text_ellipsized :: proc(
	dl: ^Draw_List,
	text: string,
	x: f32,
	box: Rect,
	max_w: f32,
	size_pt: f32,
	color: Color,
	style: Font_Style = .Regular,
) -> f32 {
	if len(text) == 0 || max_w <= 0 do return 0
	old := clip_push(dl, Rect{x, box.y, max_w, box.h})
	defer dl.clip = old
	baseline := box.y + box.h * 0.5 + size_pt * 0.35
	ell :: "…"
	key := text_fit_key(text, size_pt, max_w, style)
	cut, known := text_fit_lookup(key)
	if !known {
		cut, _ = text_fit_prefix(text, max_w, size_pt, style) // text_wrap_fit.odin
		if cut == len(text) do cut = -1
		else do cut, _ = text_fit_prefix(text, max_w - measure_text(ell, size_pt, style), size_pt, style)
		text_fit_store(key, cut)
	}
	if cut < 0 do return draw_text(dl, text, x, baseline, size_pt, color, style)
	w := draw_text(dl, text[:cut], x, baseline, size_pt, color, style)
	return w + draw_text(dl, ell, x + w, baseline, size_pt, color, style)
}

draw_text_right :: proc(
	dl: ^Draw_List,
	text: string,
	box: Rect,
	pad_right: f32,
	size_pt: f32,
	color: Color,
	style: Font_Style = .Regular,
) {
	w := measure_text(text, size_pt, style)
	draw_text_centered_y(dl, text, box.x + box.w - pad_right - w, box, size_pt, color, style)
}

draw_text_center :: proc(
	dl: ^Draw_List,
	text: string,
	box: Rect,
	size_pt: f32,
	color: Color,
	style: Font_Style = .Regular,
) {
	w := measure_text(text, size_pt, style)
	avail := max(0, box.w - 8)
	if w > avail && avail > 0 {
		draw_text_ellipsized(dl, text, box.x + 4, box, avail, size_pt, color, style)
		return
	}
	draw_text_centered_y(dl, text, box.x + (box.w - w) * 0.5, box, size_pt, color, style)
}

Wrapped_Line :: struct {
	start: int,
	end:   int,
	width: f32,
}

// Fast Unicode-safe word-wrapping (1-call fast path + word-level checks for EN/ES + rune fallback for CJK/URLs).
// Guarantees every emitted line has width <= max_w (unless a single glyph itself exceeds max_w).
wrap_text_lines :: proc(
	text: string,
	max_w, size_pt: f32,
	style: Font_Style,
	out_lines: []Wrapped_Line,
) -> int {
	if len(text) == 0 || max_w <= 0 || len(out_lines) == 0 do return 0
	if n, hit := wrap_cache_get(text, max_w, size_pt, style, out_lines); hit do return n // wrap_cache.odin
	n := wrap_text_lines_uncached(text, max_w, size_pt, style, out_lines)
	wrap_cache_put(text, max_w, size_pt, style, out_lines[:n], len(out_lines))
	return n
}

wrap_text_lines_uncached :: proc(
	text: string,
	max_w, size_pt: f32,
	style: Font_Style,
	out_lines: []Wrapped_Line,
) -> int {
	line_count := 0
	pos := 0
	n := len(text)

	for pos < n && line_count < len(out_lines) {
		for pos < n && text[pos] == ' ' && line_count > 0 {
			pos += 1
		}
		if pos >= n do break

		// Find next explicit newline
		seg_end := pos
		for seg_end < n && text[seg_end] != '\n' {
			seg_end += 1
		}

		// Longest run of bytes that fits; the line ends at the last word inside it (text_wrap_fit.odin).
		seg := text[pos:seg_end]
		fit, fit_w := text_fit_prefix(seg, max_w + 0.01, size_pt, style)
		if fit >= len(seg) {
			out_lines[line_count] = Wrapped_Line{pos, seg_end, fit_w}
			line_count += 1
			pos = (seg_end < n && text[seg_end] == '\n') ? seg_end + 1 : seg_end
			continue
		}
		line_start := pos
		word := fit
		if seg[fit] != ' ' do for word > 0 && seg[word - 1] != ' ' do word -= 1
		for word > 0 && seg[word - 1] == ' ' do word -= 1
		if word > 0 {
			out_lines[line_count] = Wrapped_Line{line_start, line_start + word, word == fit ? fit_w : measure_text(seg[:word], size_pt, style)}
			line_count += 1
			pos = line_start + word
			for pos < seg_end && text[pos] == ' ' {
				pos += 1
			}
			continue
		}

		// Unbroken token / CJK text wider than the line: as many runes as fit, at least one.
		last_fit_end := line_start + fit
		last_fit_w := fit_w
		if fit <= 0 {
			_, sz := utf8.decode_rune_in_string(seg)
			if sz <= 0 do sz = 1
			last_fit_end = min(seg_end, line_start + sz)
			last_fit_w = measure_text(text[line_start:last_fit_end], size_pt, style)
		}
		out_lines[line_count] = Wrapped_Line{line_start, last_fit_end, last_fit_w}
		line_count += 1
		pos = last_fit_end
	}
	return line_count
}

measure_text_wrapped :: proc(
	text: string,
	max_w, size_pt, line_h: f32,
	style: Font_Style = .Regular,
) -> (lines: int, height: f32) {
	buf: [32]Wrapped_Line
	lines = wrap_text_lines(text, max_w, size_pt, style, buf[:])
	height = f32(lines) * line_h
	return lines, height
}

draw_text_wrapped :: proc(
	dl: ^Draw_List,
	text: string,
	x, y, max_w, size_pt, line_h: f32,
	color: Color,
	style: Font_Style = .Regular,
) -> f32 {
	buf: [32]Wrapped_Line
	n := wrap_text_lines(text, max_w, size_pt, style, buf[:])
	total_h := f32(n) * line_h
	if n == 0 do return 0

	old := clip_push(dl, Rect{x, y, max_w, total_h + 4})
	defer dl.clip = old

	for i in 0 ..< n {
		ln := buf[i]
		line_y := y + f32(i) * line_h
		baseline := line_y + line_h * 0.5 + size_pt * 0.35
		draw_text(dl, text[ln.start:ln.end], x, baseline, size_pt, color, style)
	}
	return total_h
}

pop_utf8_rune :: proc(buf: []u8, len_ptr: ^int) {
	if len_ptr^ <= 0 do return
	_, sz := utf8.decode_last_rune(buf[:len_ptr^])
	if sz <= 0 do sz = 1
	len_ptr^ = max(0, len_ptr^ - sz)
}
