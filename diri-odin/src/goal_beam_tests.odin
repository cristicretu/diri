package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// PNGs: odin test ... -define:GOAL_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_goal_beam_png
// Writes before/after stills in both themes and GOAL_PNG_FRAMES frames of one turn (dark) for a GIF.
GOAL_PNG_OUT :: #config(GOAL_PNG_OUT, "")
GOAL_PNG_FRAMES :: 48

@(test)
test_goal_beam_png :: proc(t: ^testing.T) {
	when GOAL_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	W, H :: f32(720), f32(200)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(GOAL_PNG_OUT)
	app := &g_app
	spec := model_spec_by_id("claude-opus-5-5")
	g_marks_still = false
	defer g_goal_beam = {}

	shot :: proc(t: ^testing.T, app: ^App_State, spec: Model_Spec, draft: string, dark: bool, clock: f64, path: string) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[0], 0)
		field_clear(&app.composer_field)
		_ = field_append_text(&app.composer_field, draft, true)
		shown := goal_beam_has_goal(draft)
		g_goal_beam = {clock = clock, shown = shown, fade = shown ? 1 : 0, fade_from = shown ? 1 : 0, fade_start = -100}
		box_h := composer_desired_height(&app.composer_field, W - 80, false)
		r := Rect{40, H - 38 - box_h, W - 80, box_h}
		ime: [4]f32
		_, _, _, _ = draw_ff_input_message(&dl, r, &app.composer_field, "", "Claude Opus 5.5", spec.logo_id, false, true, false, 1, &th, .Default, -1, -1, false, &ime, nil, nil, &app.voice, &app.composer_voice_hit, .Queue, 0, &app.composer_followup_hit, false)
		field_clear(&app.composer_field)
		bg := th.surfaces[0]
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
	}

	draft :: "/goal ship the importer with tests green"
	mid_draft :: "ship the importer /goal with tests green"
	end_draft :: "ship the importer with tests green /goal"
	multi_draft :: "ship the importer\nkeep tests green /goal"
	mention_draft :: "update @src/goal_beam.odin /goal and keep tests green"
	for dark in ([2]bool{true, false}) {
		theme := dark ? "dark" : "light"
		shot(t, app, spec, "ship the importer with tests green", dark, 0, fmt.tprintf("%s/before-%s.png", GOAL_PNG_OUT, theme))
		shot(t, app, spec, draft, dark, GOAL_BEAM_TURN_SEC * 0.3, fmt.tprintf("%s/after-%s.png", GOAL_PNG_OUT, theme))
		shot(t, app, spec, mid_draft, dark, GOAL_BEAM_TURN_SEC * 0.3, fmt.tprintf("%s/mid-%s.png", GOAL_PNG_OUT, theme))
		shot(t, app, spec, end_draft, dark, GOAL_BEAM_TURN_SEC * 0.3, fmt.tprintf("%s/end-%s.png", GOAL_PNG_OUT, theme))
		shot(t, app, spec, multi_draft, dark, GOAL_BEAM_TURN_SEC * 0.3, fmt.tprintf("%s/multi-%s.png", GOAL_PNG_OUT, theme))
		shot(t, app, spec, mention_draft, dark, GOAL_BEAM_TURN_SEC * 0.3, fmt.tprintf("%s/mention-%s.png", GOAL_PNG_OUT, theme))
	}
	for i in 0 ..< GOAL_PNG_FRAMES {
		clock := GOAL_BEAM_TURN_SEC * f64(i) / f64(GOAL_PNG_FRAMES)
		shot(t, app, spec, draft, true, clock, fmt.tprintf("%s/frame-dark-%03d.png", GOAL_PNG_OUT, i))
		shot(t, app, spec, draft, false, clock, fmt.tprintf("%s/frame-light-%03d.png", GOAL_PNG_OUT, i))
	}
}
