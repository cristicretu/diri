package diri

import "core:sync"
import "core:testing"

g_ad_test_mu: sync.Mutex // g_ad is app-wide (haptics_tests.odin too)

@(test)
test_ad_count_waits_for_grains :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_ad_test_mu)
	defer sync.mutex_unlock(&g_ad_test_mu)
	saved := g_ad
	defer g_ad = saved
	buf: [12]u8
	g_ad = Archive_Dissolve{tick = -1}
	testing.expect_value(t, ad_count_text(buf[:], 12), "12")
	g_ad.pending = 2
	testing.expect_value(t, ad_count_text(buf[:], 12), "10")
	testing.expect_value(t, ad_count_text(buf[:], 1), "0")
}

@(test)
test_ad_tick_is_one_small_dip :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_ad_test_mu)
	defer sync.mutex_unlock(&g_ad_test_mu)
	saved := g_ad
	defer g_ad = saved
	g_ad = Archive_Dissolve{tick = -1}
	dy, lift := ad_tick()
	testing.expect(t, dy == 0 && lift == 0, "no tick, no motion")
	peak: f32 = 0
	for i in 0 ..= 20 {
		g_ad.tick = AD_TICK_S * f32(i) / 20
		dy, lift = ad_tick()
		peak = max(peak, dy)
		testing.expect(t, dy >= -0.001 && dy <= 1.6, "a point and a half at most")
	}
	testing.expect(t, peak > 1, "it dips")
	testing.expect(t, dy < 0.01 && lift < 0.01, "and comes back")
}

// Every grain lifts off after the front reaches it and lands in the count within the landing window.
@(test)
test_ad_grains_land_on_the_count :: proc(t: ^testing.T) {
	r := Ad_Row{rect = {10, 100, 220, 30}, ink = {1, 1, 1, 0.8}, seed = 12345, delay = 0.1, placed = true, grains = true}
	target := [2]f32{180, 600}
	arrive: f32 = 0.1 + AD_ARRIVE_S
	ember := Color{1, 0.6, 0.3, 1}
	for j in 0 ..< AD_GRAINS {
		_, early := ad_grain(&r, j, 0.1, arrive, 0, target, ember)
		testing.expect(t, !early || r.rect.x < 0, "nothing flies before the front starts")
		seen := false
		last: Ad_Grain
		for s in 0 ..< 120 {
			tm := 0.1 + f32(s) / 120
			g, ok := ad_grain(&r, j, tm, arrive, 0, target, ember)
			if ok {
				seen = true
				last = g
				testing.expect(t, g.size > 0.5 && g.size < 2.2, "fine grains")
			}
		}
		testing.expect(t, seen, "every grain flies")
		testing.expect(t, abs(last.x - target.x) < 12 && abs(last.y - target.y) < 12, "and ends at the count")
		_, late := ad_grain(&r, j, arrive + 0.1, arrive, 0, target, ember)
		testing.expect(t, !late, "gone after landing")
	}
}

// Dust comes off the row where the row is now, not where it was before the list scrolled.
@(test)
test_ad_grains_leave_from_the_scrolled_row :: proc(t: ^testing.T) {
	r := Ad_Row{rect = {10, 100, 220, 30}, ink = {1, 1, 1, 0.8}, seed = 12345, delay = 0.1, placed = true, grains = true}
	n := 0
	for j in 0 ..< AD_GRAINS do for s in 0 ..< 120 {
		tm := 0.1 + f32(s) / 120
		a, ok := ad_grain(&r, j, tm, 0.1 + AD_ARRIVE_S, 0, {180, 600}, {})
		if !ok do continue
		b, still := ad_grain(&r, j, tm, 0.1 + AD_ARRIVE_S, 40, {180, 600 - 40}, {}) // all of it 40 points up
		testing.expect(t, still && abs(a.y - 40 - b.y) < 0.01 && abs(a.x - b.x) < 0.01, "the same flight, 40 points higher")
		n += 1
		break
	}
	testing.expect(t, n > AD_GRAINS / 2)
}

// The batch clock: rows leave their places after the front, the count catches up when the grains land,
// and everything is let go.
@(test)
test_ad_timeline_lets_go :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_ad_test_mu)
	defer sync.mutex_unlock(&g_ad_test_mu)
	saved := g_ad
	defer g_ad = saved
	app := new(App_State)
	defer free(app)
	g_ad = Archive_Dissolve{tick = -1}
	g_ad.n = 2
	for k in 0 ..< 2 {
		r := &g_ad.rows[k]
		r^ = Ad_Row{idx = -1, placed = true, grains = true, delay = f32(k) * AD_STAGGER_S}
		copy(r.id[:], "gone")
		r.id_len = 4
	}
	g_ad.arrive = AD_STAGGER_S + AD_ARRIVE_S
	_, held := ad_held(-1)
	testing.expect(t, held, "held while crumbling")
	ad_frame_begin(app, 0.016) // no such agent: released at once
	testing.expect_value(t, g_ad.pending, i32(2))
	ticked := false
	for _ in 0 ..< 120 {
		ad_frame_begin(app, 0.016)
		if g_ad.tick >= 0 do ticked = true
	}
	testing.expect(t, ticked, "the count ticked")
	testing.expect_value(t, g_ad.pending, i32(0))
	testing.expect_value(t, g_ad.n, 0)
	testing.expect(t, g_ad.tick < 0, "idle again")
}

@(test)
test_ad_never_begins_with_the_shelf_open :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_ad_test_mu)
	defer sync.mutex_unlock(&g_ad_test_mu)
	saved := g_ad
	defer g_ad = saved
	g_ad = Archive_Dissolve{tick = -1}
	app := new(App_State)
	defer free(app)
	app.sbg.valid = true
	app.agent_count = 1
	app.sbg.shelf_open[1] = true
	testing.expect(t, !ad_begin(app, 0), "the open shelf shows where it went")
	testing.expect_value(t, g_ad.n, 0)
}
