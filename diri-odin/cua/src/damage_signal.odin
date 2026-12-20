package cua

import "core:os"
import "core:sync"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// SCREENCAPTUREKIT DAMAGE SIGNAL & FIRST-REPAINT SETTLE
//
// Replaces blind fixed sleeps after hover-reveal (`AXShowAlternateUI`),
// desktop actions, and iPhone Mirroring actions with event-driven first-repaint
// wakeups backed by macOS ScreenCaptureKit (`SCStream`, 256px wide,
// `showsCursor = NO`, queueDepth = 3, excluding our own cursor overlay windows,
// 30s idle auto-stop, strictly guarded by `CGPreflightScreenCaptureAccess()` so
// it never prompts TCC).
//
// When Screen Recording is ungranted, on Linux/Windows, or while a cold stream
// is warming up in the background, callers fall back cleanly to the existing
// ceiling timeout or frame-hash check.
// ═════════════════════════════════════════════════════════════════════════════

CUA_DAMAGE_UNAVAILABLE :: i32(-1)
CUA_DAMAGE_TIMEOUT     :: i32(0)
CUA_DAMAGE_CHANGED     :: i32(1)

DAMAGE_DEFAULT_IDLE_MS :: i64(30_000)

Cua_Damage_Stats :: struct {
	active:             bool,
	stream_ready:       bool,
	permission_granted: bool,
	armed:              bool,
	window_id:          u32,
	armed_token:        u64,
	latest_digest:      u64,
	frame_count:        u64,
	dirty_rect_count:   u32,
	last_activity_ms:   i64,
	last_change_ms:     i64,
}

Damage_Wait_Result :: enum u8 {
	Unavailable = 0,
	Timeout     = 1,
	Changed     = 2,
}

Damage_Dirty_Rect :: struct {
	x, y, w, h: f32,
}

// Quantized FNV-1a 64-bit digest over 32BGRA pixels (matches `cua_damage_hash_bgra_buffer`).
damage_fnv1a_bgra :: proc(bgra: []u8, width, height, stride: int) -> u64 {
	if width <= 0 || height <= 0 || stride < width * 4 || len(bgra) < (height - 1) * stride + width * 4 {
		return 0
	}
	h: u64 = 14695981039346656037
	for y in 0 ..< height {
		row_off := y * stride
		for x in 0 ..< width {
			p := row_off + x * 4
			q := (u64(bgra[p + 2] >> 3) << 10) | (u64(bgra[p + 1] >> 3) << 5) | u64(bgra[p + 0] >> 3)
			h = (h ~ q) * 1099511628211
		}
	}
	return h != 0 ? h : 1
}

// Pure thread-safe DamageSignal state machine (mirrors macOS SCStream watcher semantics
// for deterministic unit testing and cross-platform settle orchestration).
Damage_Signal_Machine :: struct {
	mu:                 sync.Mutex,
	cond:               sync.Cond,
	permission_granted: bool,
	active:             bool,
	stream_ready:       bool,
	has_baseline:       bool,
	armed:              bool,
	triggered:          bool,
	window_id:          u32,
	next_token:         u64,
	armed_token:        u64,
	triggered_token:    u64,
	armed_digest:       u64,
	armed_frame_count:  u64,
	latest_digest:      u64,
	frame_count:        u64,
	dirty_rect_count:   u32,
	waiters:            int,
	idle_timeout_ms:    i64,
	last_activity_ms:   i64,
	last_change_ms:     i64,
	auto_stopped_count: u64,
}

damage_machine_init :: proc(
	m: ^Damage_Signal_Machine,
	window_id: u32,
	permission_granted: bool,
	idle_timeout_ms := DAMAGE_DEFAULT_IDLE_MS,
) {
	if m == nil do return
	m^ = {}
	m.window_id = window_id
	m.permission_granted = permission_granted
	m.idle_timeout_ms = idle_timeout_ms > 0 ? idle_timeout_ms : DAMAGE_DEFAULT_IDLE_MS
}

// Lazily activates the watcher only when Screen Recording permission is already granted.
damage_machine_warm :: proc(m: ^Damage_Signal_Machine, now_ms: i64) -> bool {
	if m == nil do return false
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	if !m.permission_granted do return false
	m.active = true
	m.last_activity_ms = now_ms
	return true
}

// Feeds a delivered frame digest + optional dirty rects into the state machine.
// Wakes all armed waiters immediately on the first digest/dirty-region change.
damage_machine_on_frame :: proc(
	m: ^Damage_Signal_Machine,
	digest: u64,
	dirty_rects: []Damage_Dirty_Rect,
	has_dirty_info: bool,
	now_ms: i64,
) -> (woke: bool) {
	if m == nil || digest == 0 do return false
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)

	if !m.active || !m.permission_granted do return false

	dirty_cnt: u32 = 0
	dirty_area: f64 = 0
	for r in dirty_rects {
		if r.w > 0 && r.h > 0 {
			dirty_cnt += 1
			dirty_area += f64(r.w) * f64(r.h)
		}
	}

	// Fast skip when compositor reports zero dirty rects after baseline exists.
	if has_dirty_info && dirty_cnt == 0 && m.has_baseline {
		return false
	}

	m.latest_digest = digest
	m.frame_count += 1
	m.dirty_rect_count = dirty_cnt
	m.has_baseline = true
	m.stream_ready = true

	if m.armed && !m.triggered {
		digest_changed := m.armed_digest != 0 && digest != m.armed_digest
		dirty_changed := dirty_cnt > 0 && dirty_area >= 256.0 && m.frame_count > m.armed_frame_count
		if digest_changed || dirty_changed {
			m.triggered = true
			m.triggered_token = m.armed_token
			m.last_change_ms = now_ms
			sync.cond_broadcast(&m.cond)
			return true
		}
	}
	return false
}

// Arms first-repaint detection. Returns 0 if Screen Recording is ungranted or baseline isn't ready.
damage_machine_arm :: proc(m: ^Damage_Signal_Machine, now_ms: i64) -> u64 {
	if m == nil do return 0
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)

	if !m.permission_granted do return 0
	if !m.active {
		m.active = true
		m.last_activity_ms = now_ms
		return 0
	}
	m.last_activity_ms = now_ms
	if !m.stream_ready || !m.has_baseline do return 0

	m.next_token += 1
	tok := m.next_token
	m.armed = true
	m.triggered = false
	m.armed_token = tok
	m.triggered_token = 0
	m.armed_digest = m.latest_digest
	m.armed_frame_count = m.frame_count
	return tok
}

// Waits up to `timeout_ms` for the first repainted frame after `token`.
damage_machine_wait :: proc(m: ^Damage_Signal_Machine, token: u64, timeout_ms: int) -> Damage_Wait_Result {
	if m == nil || token == 0 do return .Unavailable
	timeout_ms := max(1, timeout_ms)
	t0 := time.tick_now()

	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)

	if !m.permission_granted || !m.active {
		return .Unavailable
	}
	if m.armed_token != token && m.triggered_token != token {
		return .Unavailable
	}

	m.waiters += 1
	defer {
		if m.waiters > 0 do m.waiters -= 1
		if m.armed_token == token do m.armed = false
	}

	for {
		if !m.active {
			return .Unavailable
		}
		if m.triggered && m.triggered_token == token {
			return .Changed
		}
		elapsed_ms := int(time.duration_milliseconds(time.tick_since(t0)))
		rem_ms := timeout_ms - elapsed_ms
		if rem_ms <= 0 {
			return .Timeout
		}
		_ = sync.cond_wait_with_timeout(&m.cond, &m.mu, time.Duration(rem_ms) * time.Millisecond)
	}
}

// Checks whether the watcher has been idle for >= `idle_timeout_ms` and auto-stops it cleanly.
damage_machine_tick_idle :: proc(m: ^Damage_Signal_Machine, now_ms: i64) -> (stopped: bool) {
	if m == nil do return false
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)

	if !m.active || m.waiters > 0 do return false
	if now_ms - m.last_activity_ms >= m.idle_timeout_ms {
		m.active = false
		m.stream_ready = false
		m.has_baseline = false
		m.armed = false
		m.triggered = false
		m.auto_stopped_count += 1
		sync.cond_broadcast(&m.cond)
		return true
	}
	return false
}

// ── Runtime HAL Settle Integration ───────────────────────────────────────────

@(private = "file")
damage_settle_disabled :: proc() -> bool {
	v := os.get_env("DIRI_CUA_NO_DAMAGE_SETTLE", context.temp_allocator)
	return v == "1" || v == "true"
}

// Lazily warms the macOS ScreenCaptureKit DamageSignal watcher in the background
// (strictly no-op if Screen Recording is not already granted, or on Linux/Windows).
damage_settle_warm :: proc(window_id: u32) -> bool {
	if damage_settle_disabled() do return false
	return cua_hal_damage_warm(window_id)
}

// Arms first-repaint detection before hover-reveal, desktop action, or mirror action.
// Returns 0 if unavailable/cold (caller falls back cleanly to fixed ceiling/hash).
damage_settle_arm :: proc(window_id: u32) -> u64 {
	if damage_settle_disabled() do return 0
	return cua_hal_damage_arm(window_id)
}

// Waits for the first changed frame up to `ceiling_ms`. Falls back cleanly to
// `fallback_ms` sleep if DamageSignal is unavailable (ungranted permission, Linux/Windows,
// or cold start). Returns immediately when the first repainted frame lands.
damage_settle_wait :: proc(
	window_id: u32,
	token: u64,
	ceiling_ms: int,
	fallback_ms: int,
) -> (woke_early: bool, res: Damage_Wait_Result) {
	if token != 0 && !damage_settle_disabled() {
		rc := cua_hal_damage_wait(window_id, token, i32(max(1, ceiling_ms)))
		switch rc {
		case CUA_DAMAGE_CHANGED:
			return true, .Changed
		case CUA_DAMAGE_TIMEOUT:
			return false, .Timeout
		}
	}
	if fallback_ms > 0 {
		time.sleep(time.Duration(fallback_ms) * time.Millisecond)
	}
	return false, .Unavailable
}
