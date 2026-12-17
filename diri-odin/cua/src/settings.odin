package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// SHARED CUA SETTINGS (`~/.diri-odin/cua-settings.json`) & MIRROR AUDIO MUTE
//
// Shared between `diri-cua` and the Diri desktop app (`diri-odin/src/cua_settings.odin`)
// so toggling "Mute Device Hub audio" in either place stays in sync and persists across
// restarts. `DIRI_CUA_MUTE_MIRROR=1|0` overrides the persisted setting for a process.
// ═════════════════════════════════════════════════════════════════════════════

CUA_SETTINGS_VERSION     :: 1
CUA_DEVICE_HUB_BUNDLE_ID :: "com.apple.dt.Devices"

Cua_Settings :: struct {
	mute_device_hub_audio: bool,
}

@(private = "file") g_cua_auto_muted_pid: i32
@(private = "file") g_mock_audio_muted:   bool

cua_settings_path :: proc(allocator := context.temp_allocator) -> string {
	if env := strings.trim_space(os.get_env("DIRI_CUA_SETTINGS_PATH", context.temp_allocator)); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	home := strings.trim_right(cua_home_dir(context.temp_allocator), "/\\")
	if len(home) > 0 {
		return fmt.aprintf("%s/.diri-odin/cua-settings.json", home, allocator = allocator)
	}
	return fmt.aprintf("%s/diri-odin-cua-settings.json", cua_tmp_dir(context.temp_allocator), allocator = allocator)
}

cua_settings_load :: proc(path := "") -> Cua_Settings {
	p := len(path) > 0 ? path : cua_settings_path(context.temp_allocator)
	if len(p) == 0 || cua_is_symlink(p) do return {}
	data, err := os.read_entire_file_from_path(p, context.temp_allocator)
	if err != nil || len(data) == 0 do return {}
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return {}
	obj, ok := val.(json.Object)
	if !ok do return {}
	return Cua_Settings{
		mute_device_hub_audio = jbool(obj, "mute_device_hub_audio", false),
	}
}

cua_settings_save :: proc(s: Cua_Settings, path := "") -> bool {
	p := len(path) > 0 ? path : cua_settings_path(context.temp_allocator)
	if len(p) == 0 || cua_is_symlink(p) do return false

	if slash := strings.last_index_any(p, "/\\"); slash > 0 {
		dir := p[:slash]
		if cua_is_symlink(dir) do return false
		if !cua_is_dir(dir) {
			_ = os.make_directory_all(dir, os.perm_number(0o700))
		}
		cua_chmod_owner_dir(dir)
	}

	// Preserve any unknown keys from future versions (additive format).
	extra_keys := make([dynamic]string, 0, 4, context.temp_allocator)
	extra_vals := make([dynamic]string, 0, 4, context.temp_allocator)
	if raw, rerr := os.read_entire_file_from_path(p, context.temp_allocator); rerr == nil && len(raw) > 0 {
		if val, perr := json.parse(raw, allocator = context.temp_allocator); perr == .None {
			if obj, ok := val.(json.Object); ok {
				for k, v in obj {
					if k == "version" || k == "mute_device_hub_audio" do continue
					if enc, merr := json.marshal(v, allocator = context.temp_allocator); merr == nil {
						append(&extra_keys, k)
						append(&extra_vals, string(enc))
					}
				}
			}
		}
	}

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	fmt.sbprintf(&sb, "{{\"version\":%d,\"mute_device_hub_audio\":%s",
		CUA_SETTINGS_VERSION,
		s.mute_device_hub_audio ? "true" : "false",
	)
	for i in 0 ..< len(extra_keys) {
		strings.write_byte(&sb, ',')
		write_json_string(&sb, extra_keys[i])
		strings.write_byte(&sb, ':')
		strings.write_string(&sb, extra_vals[i])
	}
	strings.write_string(&sb, "}\n")
	payload := strings.to_string(sb)

	tmp := fmt.tprintf("%s.tmp.%d", p, os.get_pid())
	if !cua_write_private_file(tmp, transmute([]u8)payload) do return false
	cua_chmod_owner_file(tmp)
	if !cua_rename_atomic(tmp, p) {
		cua_unlink_file(tmp)
		return false
	}
	cua_chmod_owner_file(p)
	return true
}

cua_env_mute_mirror_override :: proc() -> (muted: bool, has_override: bool) {
	raw := strings.to_lower(strings.trim_space(os.get_env("DIRI_CUA_MUTE_MIRROR", context.temp_allocator)), context.temp_allocator)
	switch raw {
	case "1", "true", "yes", "on":   return true, true
	case "0", "false", "no", "off":  return false, true
	}
	return false, false
}

cua_mirror_audio_should_mute :: proc(path := "") -> bool {
	if v, has := cua_env_mute_mirror_override(); has do return v
	return cua_settings_load(path).mute_device_hub_audio
}

cua_find_device_hub_pid :: proc() -> i32 {
	wins: [128]Cua_Window_Info
	n := cua_hal_list_windows(&wins[0], i32(len(wins)))
	fallback_mirror_pid: i32 = 0
	for i in 0 ..< n {
		w := &wins[i]
		if w.pid <= 0 do continue
		bid := cstr_buf_to_string(w.bundle_id[:])
		app := cstr_buf_to_string(w.app_name[:])
		if strings.equal_fold(bid, CUA_DEVICE_HUB_BUNDLE_ID) || strings.equal_fold(app, "Device Hub") {
			return w.pid
		}
		if w.is_iphone_mirror && fallback_mirror_pid == 0 {
			fallback_mirror_pid = w.pid
		}
	}
	return fallback_mirror_pid
}

cua_resolve_audio_target_pid :: proc(reg: ^Surface_Registry, surface_id: string) -> (pid: i32, is_mock: bool, is_device_hub: bool) {
	if reg != nil && (reg.mock_only || strings.has_prefix(surface_id, "mock:")) {
		return 0, true, true
	}
	pref := surface_id_prefix(surface_id)
	if (pref == "mirror" || pref == "win") && len(surface_id) > len(pref) + 1 {
		if wid, ok := strconv.parse_u64(surface_id[len(pref) + 1:]); ok && wid > 0 {
			w: Cua_Window_Info
			if cua_hal_get_window_info(u32(wid), &w) && w.pid > 0 {
				bid := cstr_buf_to_string(w.bundle_id[:])
				app := cstr_buf_to_string(w.app_name[:])
				is_dh := w.is_iphone_mirror || pref == "mirror" ||
				         strings.equal_fold(bid, CUA_DEVICE_HUB_BUNDLE_ID) ||
				         strings.equal_fold(app, "Device Hub")
				return w.pid, false, is_dh
			}
		}
	}
	return cua_find_device_hub_pid(), false, true
}

cua_audio_apply_mute :: proc(
	reg: ^Surface_Registry,
	surface_id: string,
	muted: bool,
	persist: bool,
	allocator := context.temp_allocator,
) -> (ok: bool, pid: i32, err_msg: string) {
	target_pid, is_mock, is_dh := cua_resolve_audio_target_pid(reg, surface_id)
	if persist && is_dh {
		cur := cua_settings_load()
		cur.mute_device_hub_audio = muted
		_ = cua_settings_save(cur)
	}
	if is_mock {
		g_mock_audio_muted = muted
		return true, 0, ""
	}
	if target_pid <= 0 {
		if persist && is_dh {
			// Preference saved; will apply automatically as soon as Device Hub runs.
			return true, 0, ""
		}
		return false, 0, strings.clone("no running Device Hub or target window found", allocator)
	}
	ebuf: [256]u8
	if !cua_hal_set_pid_audio_muted(target_pid, muted, &ebuf[0], i32(len(ebuf))) {
		msg := cstr_buf_to_string(ebuf[:])
		if len(msg) == 0 do msg = muted ? "could not mute process audio" : "could not unmute process audio"
		return false, target_pid, strings.clone(msg, allocator)
	}
	if muted {
		g_cua_auto_muted_pid = target_pid
	} else if g_cua_auto_muted_pid == target_pid {
		g_cua_auto_muted_pid = 0
	}
	return true, target_pid, ""
}

cua_mock_audio_is_muted :: proc() -> bool {
	return g_mock_audio_muted
}

cua_mock_audio_reset :: proc() {
	g_mock_audio_muted = false
}

// Automatically enforces the persisted `mute_device_hub_audio` preference (and
// `DIRI_CUA_MUTE_MIRROR` env override) whenever a `mirror:` session is active.
cua_sync_mirror_audio_for_surface :: proc(reg: ^Surface_Registry, surface_id: string) {
	if reg == nil || reg.mock_only || surface_id_prefix(surface_id) != "mirror" do return
	want := cua_mirror_audio_should_mute()
	pid, _, _ := cua_resolve_audio_target_pid(reg, surface_id)
	if pid <= 0 do return
	if want {
		if !cua_hal_is_pid_audio_muted(pid) {
			if cua_hal_set_pid_audio_muted(pid, true, nil, 0) {
				g_cua_auto_muted_pid = pid
			}
		}
	} else if g_cua_auto_muted_pid == pid && cua_hal_is_pid_audio_muted(pid) {
		_ = cua_hal_set_pid_audio_muted(pid, false, nil, 0)
		g_cua_auto_muted_pid = 0
	}
}
