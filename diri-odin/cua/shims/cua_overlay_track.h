// Pure, deterministic window-tracking state machine for macOS CUA overlays.
//
// Shared between the live macOS overlay (macos_cua_overlay.m) and cross-platform
// unit tests so every drag-hide, settle-reattach, off-Space, minimize, and close
// transition is verified identically to runtime behavior.
#pragma once

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

typedef enum {
    CUA_TRACK_ATTACHED  = 0, // snapped 1:1 to target window, alpha = 1.0
    CUA_TRACK_DRAGGING  = 1, // active user drag / resize / slide: faded to 0.0 until settled
    CUA_TRACK_OFFSCREEN = 2, // minimized, app hidden, or on another macOS Space: ordered out
    CUA_TRACK_CLOSED    = 3, // target window destroyed: close lane
} CuaTrackMode;

typedef enum {
    CUA_TRACK_FADE_NONE = 0,
    CUA_TRACK_FADE_OUT  = 1, // 45 ms ease-out to 0.0 on drag start
    CUA_TRACK_FADE_IN   = 2, // 80 ms ease-out to 1.0 on settle / onscreen return
} CuaTrackFade;

typedef struct {
    double x, y, w, h;
} CuaTrackRect;

typedef struct {
    int32_t      mode;                  // CuaTrackMode
    CuaTrackRect last_frame;
    bool         has_frame;
    bool         saw_mouse_during_drag;
    int32_t      consecutive_moves;
    double       last_move_sec;
    double       drag_enter_sec;
    double       last_z_check_sec;
} CuaTrackState;

typedef struct {
    int32_t mode;          // resulting CuaTrackMode
    int32_t fade;          // CuaTrackFade
    double  fade_dur_sec;  // fade duration in seconds (0 when fade == NONE)
    bool    snap_frame;    // snap panel & layers immediately with disableActions:YES
    bool    reassert_z;    // enforce NSWindowAbove relativeTo:target_wid
    bool    show_panel;    // order panel back in (returning from OFFSCREEN)
    bool    hide_panel;    // order panel out (entering OFFSCREEN)
    bool    close_lane;    // close lane (entering CLOSED)
    bool    suspend_rim;   // pause Metal rim display link while hidden or dragging
    bool    high_rate;     // run tracking CADisplayLink at 120 Hz vsync
} CuaTrackAction;

static const double CUA_TRACK_MOVE_EPS_PT       = 0.5;
static const double CUA_TRACK_DRAG_MOUSE_PT     = 2.0;
static const double CUA_TRACK_CONSEC_WINDOW_SEC = 0.140;
static const double CUA_TRACK_SETTLE_SEC        = 0.060;
static const double CUA_TRACK_FADE_OUT_SEC      = 0.045;
static const double CUA_TRACK_FADE_IN_SEC       = 0.080;
static const double CUA_TRACK_REDUCE_FADE_SEC   = 0.010;
static const double CUA_TRACK_HIGH_RATE_HOLD    = 0.350;
static const double CUA_TRACK_Z_CHECK_INTERVAL  = 0.250;

static inline void cua_track_state_init(CuaTrackState *st, CuaTrackRect initial_frame, bool onscreen, double now_sec) {
    if (!st) return;
    st->mode = onscreen ? CUA_TRACK_ATTACHED : CUA_TRACK_OFFSCREEN;
    st->last_frame = initial_frame;
    st->has_frame = (initial_frame.w >= 8.0 && initial_frame.h >= 8.0);
    st->saw_mouse_during_drag = false;
    st->consecutive_moves = 0;
    st->last_move_sec = now_sec - 10.0;
    st->drag_enter_sec = 0.0;
    st->last_z_check_sec = now_sec;
}

static inline CuaTrackAction cua_track_step(
    CuaTrackState *st,
    double now_sec,
    bool exists,
    bool onscreen,
    CuaTrackRect frame,
    bool mouse_down,
    bool reduce_motion
) {
    CuaTrackAction act = {0};
    if (!st) return act;

    if (!exists) {
        st->mode = CUA_TRACK_CLOSED;
        st->consecutive_moves = 0;
        st->saw_mouse_during_drag = false;
        act.mode = CUA_TRACK_CLOSED;
        act.close_lane = true;
        act.suspend_rim = true;
        return act;
    }

    if (!onscreen) {
        bool was_visible = (st->mode != CUA_TRACK_OFFSCREEN);
        st->mode = CUA_TRACK_OFFSCREEN;
        st->consecutive_moves = 0;
        st->saw_mouse_during_drag = false;
        if (frame.w >= 8.0 && frame.h >= 8.0) {
            st->last_frame = frame;
            st->has_frame = true;
        }
        act.mode = CUA_TRACK_OFFSCREEN;
        act.hide_panel = was_visible;
        act.suspend_rim = true;
        act.high_rate = false;
        return act;
    }

    // Returning from off-Space / minimized / hidden: snap to live frame and fade in cleanly.
    if (st->mode == CUA_TRACK_OFFSCREEN) {
        st->mode = CUA_TRACK_ATTACHED;
        st->last_frame = frame;
        st->has_frame = true;
        st->consecutive_moves = 0;
        st->saw_mouse_during_drag = false;
        st->last_z_check_sec = now_sec;
        act.mode = CUA_TRACK_ATTACHED;
        act.snap_frame = true;
        act.show_panel = true;
        act.reassert_z = true;
        act.fade = CUA_TRACK_FADE_IN;
        act.fade_dur_sec = reduce_motion ? CUA_TRACK_REDUCE_FADE_SEC : CUA_TRACK_FADE_IN_SEC;
        act.suspend_rim = false;
        act.high_rate = true;
        return act;
    }

    if (!st->has_frame) {
        st->has_frame = true;
        st->last_frame = frame;
        st->mode = CUA_TRACK_ATTACHED;
        st->last_z_check_sec = now_sec;
        act.mode = CUA_TRACK_ATTACHED;
        act.snap_frame = true;
        act.reassert_z = true;
        act.high_rate = mouse_down;
        return act;
    }

    double dx = fabs(frame.x - st->last_frame.x);
    double dy = fabs(frame.y - st->last_frame.y);
    double dw = fabs(frame.w - st->last_frame.w);
    double dh = fabs(frame.h - st->last_frame.h);
    double max_delta = fmax(fmax(dx, dy), fmax(dw, dh));
    bool moved = (max_delta > CUA_TRACK_MOVE_EPS_PT);

    if (st->mode == CUA_TRACK_ATTACHED) {
        if (moved) {
            if (st->consecutive_moves > 0 && (now_sec - st->last_move_sec) <= CUA_TRACK_CONSEC_WINDOW_SEC) {
                st->consecutive_moves += 1;
            } else {
                st->consecutive_moves = 1;
            }
            st->last_frame = frame;
            st->last_move_sec = now_sec;

            bool start_drag = (mouse_down && max_delta > CUA_TRACK_DRAG_MOUSE_PT) ||
                              (st->consecutive_moves >= 2);
            if (start_drag) {
                st->mode = CUA_TRACK_DRAGGING;
                st->drag_enter_sec = now_sec;
                st->saw_mouse_during_drag = mouse_down;
                act.mode = CUA_TRACK_DRAGGING;
                act.fade = CUA_TRACK_FADE_OUT;
                act.fade_dur_sec = reduce_motion ? CUA_TRACK_REDUCE_FADE_SEC : CUA_TRACK_FADE_OUT_SEC;
                act.suspend_rim = true;
                act.high_rate = true;
                return act;
            }

            // Single isolated programmatic move/resize: snap instantaneously with zero fade flicker.
            st->last_z_check_sec = now_sec;
            act.mode = CUA_TRACK_ATTACHED;
            act.snap_frame = true;
            act.reassert_z = true;
            act.high_rate = true;
            return act;
        }

        if ((now_sec - st->last_move_sec) > CUA_TRACK_CONSEC_WINDOW_SEC) {
            st->consecutive_moves = 0;
        }
        act.mode = CUA_TRACK_ATTACHED;
        if ((now_sec - st->last_z_check_sec) >= CUA_TRACK_Z_CHECK_INTERVAL) {
            act.reassert_z = true;
            st->last_z_check_sec = now_sec;
        }
        act.high_rate = mouse_down || ((now_sec - st->last_move_sec) < CUA_TRACK_HIGH_RATE_HOLD);
        return act;
    }

    // CUA_TRACK_DRAGGING
    if (moved) {
        st->last_frame = frame;
        st->last_move_sec = now_sec;
        if (mouse_down) st->saw_mouse_during_drag = true;
        act.mode = CUA_TRACK_DRAGGING;
        act.suspend_rim = true;
        act.high_rate = true;
        return act;
    }

    double quiet = now_sec - st->last_move_sec;
    bool mouse_released = (!st->saw_mouse_during_drag) || (!mouse_down);
    if (mouse_released && quiet >= CUA_TRACK_SETTLE_SEC) {
        st->mode = CUA_TRACK_ATTACHED;
        st->consecutive_moves = 0;
        st->saw_mouse_during_drag = false;
        st->last_z_check_sec = now_sec;
        act.mode = CUA_TRACK_ATTACHED;
        act.snap_frame = true;
        act.reassert_z = true;
        act.fade = CUA_TRACK_FADE_IN;
        act.fade_dur_sec = reduce_motion ? CUA_TRACK_REDUCE_FADE_SEC : CUA_TRACK_FADE_IN_SEC;
        act.suspend_rim = false;
        act.high_rate = true;
        return act;
    }

    act.mode = CUA_TRACK_DRAGGING;
    act.suspend_rim = true;
    act.high_rate = true;
    return act;
}
