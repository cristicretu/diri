package diri

import "core:math"
import "core:slice"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// Now and then a message is sent another way: the sheet floods and a jet carries it up, a cloud swells
// under it, it goes as a balloon on a hose. Ten of them (Sur_Kind). Most sends stay as they are.
//
//   · only for the message that begins a chat, sent from the home (⌘T), of up to three lines;
//   · one comes after 2 to 6 plain ones, never the same one again before all ten have been;
//   · it is on the home already, round the box, and every key stirs it. Left alone it slows down and stands
//     still, and no frame is drawn; gone from the home without a message, it has had its turn;
//   · with Enter the composer comes down to its place with the words in it, and all of it with the composer;
//     it takes the words along, sets them down where the message belongs, and leaves. The composer takes
//     keys all the while. About three seconds. A message it can't take goes as always, and it just leaves.
//
// How it is drawn: the composer and the message are drawn as always, into pictures of their own
// (surprise_bridge.m; on Linux and Windows plat/plat_surprise.h); surprise.shader bends, wets and lights those, and what is round them. The programs
// of the next one are made when the home it is due on opens; one that isn't ready by the send waits for the
// next. Nothing is held, and no frame drawn, outside of one.
//
// Not there: with Reduce Motion, in a split, on a Canvas tile, in the snow week (the snowball is the
// send then: christmas.odin), and on a computer without a graphics card, where the processor would draw them. One whose frames come
// too slowly stops, and no more come until the app starts again.
// surprise_worlds.odin: the ten. DIRI_SURPRISE=cloud (or any, or all of them in turn: all) makes every send one.
// ═════════════════════════════════════════════════════════════════════════════

Sur_Kind :: enum u8 { Flood, Zero, Snow, Cloud, Balloon, Meadow, Falls, Seeds, Leaves, Lantern }

SUR_SETTING := [Locale][2]string{ // the switch, and the line under it
	.EN = {"Surprise animations", "Sometimes one plays when you start a new chat"},
	.ES = {"Animaciones sorpresa", "A veces aparece una al empezar un chat nuevo"},
	.ZH = {"惊喜动画", "开始新对话时偶尔出现"},
	.JA = {"サプライズアニメーション", "新しいチャットを始めると、ときどき表示されます"},
	.KO = {"깜짝 애니메이션", "새 채팅을 시작할 때 가끔 나타납니다"},
}

SUR_GAP_MIN :: 2 // plain ones between two
SUR_GAP_MAX :: 6
SUR_PICS :: 6 // places for pictures (foil_skin)
SUR_LINES_MAX :: 3 // a longer message goes as always
SUR_FALL :: f32(0.24) // the composer is on its way down for so long before anything comes …
SUR_LAND :: f32(0.52) // … and in its place by then, from the start
SUR_CARRY :: f32(0.42) // what was on the home already comes down with it, and takes the words after so long
SUR_HOME_WAIT :: f32(0.35) // the home is there for so long first …
SUR_HOME_RISE :: f32(1.1) // … then it comes up
SUR_CALM :: f32(20) // on the home: seconds without a key or the pointer until it stands still

// Seconds. The message leaves its place at `lead`; the rest count from there: it is where it belongs at
// `hit` and has settled by `done`; what came begins to leave at `out` and is gone at `end`.
Sur_Times :: struct { lead, hit, done, out, end: f32 }
SUR_TIMES := [Sur_Kind]Sur_Times{
	.Flood   = {0.50, 0.66, 1.40, 2.20, 2.90},
	.Zero    = {0.40, 1.08, 1.80, 2.20, 2.80},
	.Snow    = {0.45, 0.60, 1.90, 1.90, 2.60},
	.Cloud   = {0.55, 1.10, 2.10, 2.10, 2.90},
	.Balloon = {0.45, 1.15, 2.50, 2.60, 3.20},
	.Meadow  = {0.50, 1.50, 1.75, 1.85, 2.55},
	.Falls   = {0.45, 1.18, 1.75, 2.00, 2.70},
	.Seeds   = {0.50, 1.55, 2.00, 2.10, 2.80},
	.Leaves  = {0.50, 1.42, 1.85, 2.55, 3.20},
	.Lantern = {0.40, 1.50, 2.50, 2.85, 3.45},
}

// Matches PROGS in surprise_bridge.m.
Sur_Prog :: enum i32 {
	Card, Spots, Low,
	Flood_Tank, Flood_Card, Flood_Bub, Flood_Jet,
	Zero_Blob, Zero_Drop,
	Snow_Bank, Snow_Ball, Snow_Clump,
	Cloud_Sky,
	Foil_Skin, Cord,
	Grass, Sheet,
	Falls_Water, Falls_Card, Spray,
	Stem, Seed, Core, Plate, Word,
	Leaf, Leaf_Note, Leaf_Press,
	Lamp, Lamp_Box, Lamp_Halo, Lamp_Note,
}

@(rodata)
SUR_PROGS := [Sur_Kind][]Sur_Prog{
	.Flood   = {.Card, .Spots, .Flood_Tank, .Flood_Card, .Flood_Bub, .Flood_Jet},
	.Zero    = {.Card, .Spots, .Zero_Blob, .Zero_Drop},
	.Snow    = {.Card, .Spots, .Snow_Bank, .Snow_Ball, .Snow_Clump},
	.Cloud   = {.Card, .Low, .Cloud_Sky},
	.Balloon = {.Card, .Foil_Skin, .Cord},
	.Meadow  = {.Card, .Spots, .Grass, .Sheet},
	.Falls   = {.Card, .Falls_Water, .Falls_Card, .Spray},
	.Seeds   = {.Card, .Stem, .Seed, .Core, .Plate, .Word},
	.Leaves  = {.Card, .Spots, .Leaf, .Leaf_Note, .Leaf_Press},
	.Lantern = {.Card, .Spots, .Lamp, .Lamp_Box, .Lamp_Halo, .Lamp_Note},
}

// Matches U in surprise.shader.
Sur_Common :: struct {
	box_rect, box, mail, mail_rect, sheet, ground, fill: [4]f32,
	res, eye:                                            [2]f32,
	dpr, time, day, veil:                                f32,
	sheet_r, box_r, mail_r, top:                         f32,
	hit:                                                 [10][4]f32,
	wl:                                                  [132]f32,
	paper, bare:                                         f32,
	_:                                                   [2]f32,
	drop:                                                [4]f32,
}
#assert(size_of(Sur_Common) == 220 * 4)

// Matches DiriSurDraw in surprise_bridge.h.
Sur_Draw :: struct {
	prog:                            Sur_Prog,
	layer, verts, strip:             i32,
	first, count, low, _pad:         i32,
	k:                               [8][4]f32,
}
#assert(size_of(Sur_Draw) == 160)

// Matches DiriSurFrame.
Sur_Frame :: struct {
	back, box0, box1, note0, words0, note1: i32,
	box_rect, note_rect:                    [4]f32,
	common:                                 Sur_Common,
	draws:                                  [^]Sur_Draw,
	inst:                                   [^]f32,
	draw_n, inst_n:                         i32,
}

foreign import surprise_lib { PLATFORM_LIB }
@(default_calling_convention = "c")
foreign surprise_lib {
	diri_os_surprise_can     :: proc() -> bool --- // false without a graphics card
	diri_os_surprise_prepare :: proc(progs: [^]Sur_Prog, n: i32) --- // again and again until ready: Windows makes one each time
	diri_os_surprise_ready   :: proc() -> bool ---
	diri_os_surprise_frame   :: proc(f: ^Sur_Frame) ---
	diri_os_surprise_bytes   :: proc() -> i32 ---
}

Surprise :: struct {
	off:     bool, // Settings › Appearance
	held:    bool, // tests: none comes
	pics:    [SUR_PICS][4]f32, // the pictures in the box
	pic_n:   int,
	seen:    u16,  // which have been, since all ten last had (kept: state_store.odin)
	wait:    int,  // plain sends until the next; 0: the next send
	rolled:  bool,
	next:    Sur_Kind,
	primed:  bool, // its programs are being made, or are there
	always:  bool, // DIRI_SURPRISE
	heavy:   bool, // this computer can't keep up with them: none until the app starts again
	pace:    Sur_Pace,
	fixed:   bool, // … and always this one
	seed:    u32,

	stay:    bool, // it is on the home
	at_home: bool, // … which is drawn this frame
	home_t:  f32,  // how long the home has been there
	calm:    f32,  // … since the last key or the pointer moved
	easy:    f32,  // 1 it moves, 0 it stands still
	pointer: [2]f32,
	caret:   f32,
	title:   Rect, // the home's
	keys:    int, // in the box, last frame

	on:      bool, // the message is sent
	up:      bool, // it was on the home before
	noted:   bool, // it has the message
	leaving: bool, // the message goes as always
	kind:    Sur_Kind,
	t:       f32,
	fly:     f32, // since Enter
	rise:    f32, // how far it has come, 0 .. 1
	gone:    f32, // … and left, without a message
	clock:   f32, // what the water and the wind go by
	tid_buf: [96]u8,
	tid_len: int,
	lift:    f32, // the words made room for the next ones, typed already
	typed:   int,

	// This frame's, as it is drawn.
	got:     bool, // the composer was
	frame:   Sur_Frame,
	down:    [2]f32, // how far the composer still is from its place
	start:   [2]f32, // the middle of the words, where they were written
	from:    [2]f32, // … and once the composer is in its place
	home:    Rect,   // the composer's box on the home, last frame
	home_r:  Rect,   // … and all of the composer
	note:    Rect,   // the bubble, where it belongs
	draws:   [dynamic]Sur_Draw,
	inst:    [dynamic]f32,

	using w: Sur_World,
}

g_sur := Surprise{held = ODIN_TEST} // by chance one may be due: in tests only where it is asked for

// ── When ─────────────────────────────────────────────────────────────────────

sur_rand :: proc() -> f32 { // 0 ..< 1
	if g_sur.seed == 0 do g_sur.seed = u32(now_unix_ms()) | 1
	x := g_sur.seed
	x ~= x << 13
	x ~= x >> 17
	x ~= x << 5
	g_sur.seed = x
	return f32(x >> 8) / f32(1 << 24)
}

// Which one next, of those that haven't been; all ten: they begin again, but not with the last one.
sur_pick :: proc(seen: u16, last: Sur_Kind, r: f32) -> (k: Sur_Kind, left: u16) {
	all := u16(1) << len(Sur_Kind) - 1
	left = seen & all
	free := all &~ left
	if free == 0 {
		left = 0
		free = all &~ (u16(1) << u8(last))
	}
	n := 0
	for i in 0 ..< len(Sur_Kind) do if free & (u16(1) << u8(i)) != 0 do n += 1
	at := min(int(r * f32(n)), n - 1)
	for i in 0 ..< len(Sur_Kind) do if free & (u16(1) << u8(i)) != 0 {
		if at == 0 do return Sur_Kind(i), left
		at -= 1
	}
	return
}

sur_roll :: proc() {
	first := !g_sur.rolled // since the app started: it may be the very first one, for who begins few chats at a time
	g_sur.rolled = true
	if !g_sur.fixed do g_sur.next, g_sur.seen = sur_pick(g_sur.seen, g_sur.kind, sur_rand())
	lo := first ? 0 : SUR_GAP_MIN
	g_sur.wait = g_sur.always ? 0 : lo + int(sur_rand() * f32(SUR_GAP_MAX - lo + 1))
}

sur_env :: proc(v: string) { // app_init: DIRI_SURPRISE
	if len(v) == 0 do return
	g_sur.always = true
	for name, k in SUR_NAMES do if v == name do g_sur.next, g_sur.fixed = k, true
}
@(rodata)
SUR_NAMES := [Sur_Kind]string{
	.Flood = "flood", .Zero = "zero", .Snow = "snow", .Cloud = "cloud", .Balloon = "balloon",
	.Meadow = "meadow", .Falls = "falls", .Seeds = "seeds", .Leaves = "leaves", .Lantern = "lantern",
}

@(private = "file")
sur_wanted :: proc() -> bool {
	return !g_sur.held && !g_sur.off && !g_sur.heavy && diri_os_surprise_can() && !g_marks_still && !xm_throws()
}

// On the home, once its composer is drawn (`r`: all of it, `box`: the box, `typed`: how much is in it):
// makes the programs of the next one, and lets it come. Returns whether it needs another frame.
sur_home :: proc(r, box: Rect, typed: int, caret: f32, pointer: [2]f32, dt: f32) -> bool {
	g_sur.home_r, g_sur.home = r, box
	if g_sur.on do return false
	g_sur.at_home = true
	if g_sur.stay && g_sur.heavy do return true // on its way out
	if !sur_wanted() || glass_enabled() || box.w < 380 {
		if g_sur.stay do sur_end()
		return false
	}
	if !g_sur.rolled do sur_roll()
	if g_sur.wait > 0 do return false
	g_sur.primed = true
	list := SUR_PROGS[g_sur.next]
	diri_os_surprise_prepare(raw_data(list), i32(len(list)))
	g_sur.home_t += min(dt, 0.05)
	if !g_sur.stay {
		if g_sur.home_t < SUR_HOME_WAIT || !diri_os_surprise_ready() do return g_sur.home_t < 5
		g_sur.stay, g_sur.kind = true, g_sur.next
		g_sur.up, g_sur.noted, g_sur.leaving = false, false, false
		g_sur.t, g_sur.clock = SUR_TIMES[g_sur.kind].lead - 1, 20 + sur_rand() * 60
		g_sur.rise, g_sur.gone, g_sur.calm, g_sur.easy = 0, 0, 0, 1
		g_sur.keys = typed
		g_sur.pace = {}
		sur_world_clear()
	}
	if typed != g_sur.keys || pointer != g_sur.pointer do g_sur.calm = 0
	g_sur.pointer, g_sur.caret = pointer, caret
	return g_sur.calm < SUR_CALM
}

// Whether it can go another way at all: short, and landing in sight. Its pictures are in their row already.
sur_fits :: proc(plain: bool, lines: f32, br, view: Rect) -> bool {
	return plain && lines <= SUR_LINES_MAX + 0.5 && br.h <= view.h * 0.5 && br.y >= view.y - 1 && br.y + br.h <= view.y + view.h + 60
}

// A message is on its way from the composer to `br` (home_send.odin). True: this one goes another way.
sur_begin :: proc(tid: string, plain: bool, lines: f32, br, view: Rect) -> bool {
	if g_sur.on do return false
	if g_sur.stay { // it comes along from the home, with the message or only with the composer
		g_sur.stay = false
		if !g_sur.got || !sur_wanted() {
			sur_end()
			return false
		}
		g_sur.up = true
		g_sur.noted = sur_fits(plain, lines, br, view)
		g_sur.leaving = !g_sur.noted
		if g_sur.noted do g_sur.t = SUR_TIMES[g_sur.kind].lead - SUR_CARRY
		sur_sent(tid)
		return g_sur.noted
	}
	if !sur_wanted() do return false
	if !g_sur.rolled do sur_roll()
	if g_sur.wait > 0 {
		g_sur.wait -= 1
		return false
	}
	if !sur_fits(plain, lines, br, view) do return false
	if !g_sur.got || g_sur.frame.common.box.z < 380 || g_sur.home.w <= 0 || glass_enabled() || !g_sur.primed || !diri_os_surprise_ready() do return false
	g_sur.kind = g_sur.next
	g_sur.t, g_sur.clock = -SUR_FALL, 20 + sur_rand() * 60
	g_sur.up, g_sur.noted, g_sur.leaving = false, true, false
	g_sur.rise, g_sur.gone = 0, 0
	sur_world_clear()
	sur_sent(tid)
	return true
}

@(private = "file")
sur_sent :: proc(tid: string) {
	g_sur.on = true
	g_sur.fly, g_sur.lift, g_sur.easy = 0, 0, 1
	g_sur.tid_len = min(len(tid), len(g_sur.tid_buf))
	copy(g_sur.tid_buf[:g_sur.tid_len], tid)
	g_sur.seen |= u16(1) << u8(g_sur.kind)
	if !g_sur.always do persist_prefs_to_daemon(&g_app)
	g_sur.pace = {}
}

// Whether the frames come fast enough. Judged by the time between them; longer ones than SUR_AWAY don't count:
// the window was covered, or the computer busy for a moment.
SUR_SLOW :: 0.045
SUR_AWAY :: 0.19
SUR_JUDGE :: 12 // frames
Sur_Pace :: struct { last: time.Tick, n, slow: int }
sur_too_slow :: proc(p: ^Sur_Pace, secs: f64) -> bool {
	if secs <= 0 || secs >= SUR_AWAY do return false
	p.n += 1
	if secs > SUR_SLOW do p.slow += 1
	if p.n < SUR_JUDGE do return false
	late := p.slow * 3 >= p.n * 2
	p.n, p.slow = 0, 0
	return late
}

sur_end :: proc() {
	if g_sur.stay && g_sur.rise >= 1 do g_sur.seen |= u16(1) << u8(g_sur.kind) // seen on the home, and left there: that was it
	if g_sur.on || g_sur.stay && g_sur.rise >= 1 do sur_roll()
	g_sur.on, g_sur.stay = false, false
	g_sur.home_t = 0
	sur_drop()
}

// Its programs and pictures go, and with them the particles.
@(private = "file")
sur_drop :: proc() {
	if g_sur.primed do diri_os_surprise_frame(nil)
	g_sur.primed = false
	delete(g_sur.draws)
	delete(g_sur.inst)
	g_sur.draws, g_sur.inst = nil, nil
	sur_world_clear()
}

sur_set_off :: proc(off: bool) {
	g_sur.off = off
	if off do sur_end()
}

// From Enter on.
sur_dur_of :: proc(k: Sur_Kind, up: bool) -> f32 { return (up ? SUR_CARRY : SUR_FALL + SUR_TIMES[k].lead) + SUR_TIMES[k].end }
sur_dur :: proc() -> f32 { return g_sur.leaving ? SUR_LAND + 0.06 : sur_dur_of(g_sur.kind, g_sur.up) }
// How much of its way down the composer still has: 1 .. 0.
sur_far :: proc() -> f32 { return g_sur.on ? math.pow(1 - clamp(g_sur.fly / SUR_LAND, 0, 1), 3) : 0 }
// It brings the composer down from the home: nothing else fades it in or out.
sur_brings :: proc() -> bool { return g_sur.on && (g_sur.noted || g_sur.leaving) }
sur_age :: proc() -> f32 { return g_sur.t - SUR_TIMES[g_sur.kind].lead }

// ── The frame ────────────────────────────────────────────────────────────────

sur_frame_begin :: proc() {
	g_sur.got = false
	if !g_sur.at_home && !g_sur.stay do g_sur.home_t = 0
	g_sur.at_home = false
	g_sur.frame.note0, g_sur.frame.note1 = 0, 0
}

// Between the conversation and what stands over it: the ground goes in here.
sur_mark_back :: proc(dl: ^Draw_List) { g_sur.frame.back = dl.count }

// While the words are still leaving, the box doesn't ask for the next ones.
sur_placeholder :: proc(ph: string) -> string {
	return g_sur.on && (g_sur.leaving ? g_sur.fly : sur_age()) < 0.30 || home_send_fresh() ? "" : ph
}

// The composer's quads lie between these two. `r`: all of it; `box`: the box.
sur_box_lo :: proc(dl: ^Draw_List) { g_sur.frame.box0 = dl.count }
sur_box_hi :: proc(dl: ^Draw_List, r, box: Rect, typed: int) {
	g_sur.typed = typed
	f := &g_sur.frame
	f.box1 = dl.count
	g_sur.got = f.box1 > f.box0
	px := max(diri_os_pixel_scale(), 1)
	x, y := math.floor((r.x - 26) * px) / px, math.floor((min(r.y, box.y) - 26) * px) / px
	f.box_rect = {x, y, math.ceil((r.x + r.w + 26 - x) * px) / px, math.ceil((max(r.y + r.h, box.y + box.h) + 26 - y) * px) / px}
	f.common.box_rect = f.box_rect
	f.common.box = {box.x, box.y, box.w, box.h}
	f.note0, f.words0, f.note1 = f.box1, f.box1, f.box1 // no message yet (sur_note)
	f.note_rect = {box.x, box.y, 16, 16}
	sur_find_pics(dl.quads[f.box0:f.box1], g_sur.pics[:], &g_sur.pic_n)
}

// Where the pictures in the box are: on the balloon they are printed whole, however dark. More than there
// is room for share the last place.
sur_find_pics :: proc(quads: []Quad, out: [][4]f32, n: ^int) {
	n^ = 0
	for q in quads {
		if q.kind < 2.5 || q.kind > 3.5 || q.w < 24 || q.h < 24 do continue // an emoji is smaller
		x0, y0, x1, y1 := q.x, q.y, q.x + q.w, q.y + q.h
		if q.clip_w > 0 && q.clip_h > 0 do x0, y0, x1, y1 = max(x0, q.clip_x), max(y0, q.clip_y), min(x1, q.clip_x + q.clip_w), min(y1, q.clip_y + q.clip_h)
		if x1 - x0 < 2 || y1 - y0 < 2 do continue
		if n^ < len(out) {
			out[n^] = {x0, y0, x1 - x0, y1 - y0}
			n^ += 1
			continue
		}
		l := &out[len(out) - 1]
		x0, y0, x1, y1 = min(x0, l.x), min(y0, l.y), max(x1, l.x + l.z), max(y1, l.y + l.w)
		l^ = {x0, y0, x1 - x0, y1 - y0}
	}
}

// The home's own things, drawn before the composer since `lo`: they stand in front of it all, and the
// ground goes in behind them.
sur_home_front :: proc(dl: ^Draw_List, lo: i32) {
	f := &g_sur.frame
	if !g_sur.stay || !g_sur.got || lo < 0 || lo > f.box0 do return
	slice.rotate_left(dl.quads[lo:f.box1], int(f.box0 - lo))
	f.back, f.box0, f.box1 = lo, lo, lo + f.box1 - f.box0
	f.note0, f.words0, f.note1 = f.box1, f.box1, f.box1
}

// Under one of the home's buttons, which are only an outline: so its words can be read over what is there.
sur_home_plate :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, much: f32 = 1) {
	if !g_sur.stay || r.w <= 0 || theme_skin(th).button_style != .Flat do return
	g := composer_blur_bg_rgb(th)
	draw_rect(dl, r, Color{g[0], g[1], g[2], SUR_PLATE * much * sur_smooth(g_sur.rise) * (1 - sur_smooth(g_sur.gone))}, radius)
}
SUR_PLATE :: 0.88

// The same under the row below the box, where leaves, grass or a cloud would come between its words.
sur_home_row :: proc(dl: ^Draw_List, r, box: Rect, th: ^Theme) {
	if !g_sur.stay || g_sur.kind != .Leaves && g_sur.kind != .Meadow && g_sur.kind != .Cloud do return
	y := box.y + box.h + 5
	sur_home_plate(dl, {r.x, y, r.w, max(r.y + r.h - y, 24)}, 12, th, g_sur.kind == .Cloud ? 0.6 : 1)
}

// What swells past the box: how far the home's title goes up for it, and its buttons down.
sur_home_room :: proc() -> (up, down: f32) {
	if !g_sur.stay do return
	k := sur_smooth(g_sur.rise) * (1 - sur_smooth(g_sur.gone))
	#partial switch g_sur.kind {
	case .Zero:    return 26 * k, 24 * k
	case .Balloon: return 14 * k, 6 * k
	case .Flood:   return 6 * k, 4 * k
	case .Falls:   return 8 * k, 0
	case .Snow:    return 6 * k, 0
	}
	return
}

sur_has :: proc(i: i32) -> bool { return i >= g_sur.frame.box0 && i < g_sur.frame.box1 }

// The message's, drawn where it belongs. `lo`: its bubble's first quad, `words`: its words' first.
sur_note :: proc(dl: ^Draw_List, lo, words: i32, br: Rect, from: [2]f32, tx, ty, lh: f32, radius: f32) {
	f := &g_sur.frame
	f.note0, f.words0, f.note1 = lo, words, dl.count
	px := max(diri_os_pixel_scale(), 1)
	x, y := math.floor((br.x - 8) * px) / px, math.floor((br.y - 8) * px) / px
	f.note_rect = {x, y, math.ceil((br.x + br.w + 8 - x) * px) / px, math.ceil((br.y + br.h + 8 - y) * px) / px}
	f.common.mail_rect = f.note_rect
	f.common.mail = {br.x, br.y, br.w, br.h}
	f.common.mail_r = radius
	g_sur.note = br
	b, h := f.common.box, g_sur.home
	g_sur.start = from
	g_sur.from = {from.x - h.x + b.x, b.y + b.w * 0.5 - (br.h - (ty - br.y) * 2 - lh) * 0.5} // more than a line stands out of its top
	if g_sur.kind == .Seeds do sur_cut_words(dl.quads[words:dl.count], br, tx, ty, lh)
}

// How much of the bubble is there round the words, as they leave.
sur_bubble_a :: proc(lines: f32) -> f32 {
	if g_sur.kind == .Seeds do return 1
	from := lines > 1.5 ? g_sur.fly : sur_age() // more than a line stands out of the box, which is small again
	return max(sur_smooth(from / 0.22), g_sur.lift)
}

// After everything it may touch. `typed`: what the box says now matters only while it is empty.
sur_draw :: proc(dl: ^Draw_List, th: ^Theme, tid: string, width, height: f32, sheet, view: Rect, dt: f32) -> bool {
	if !g_sur.on && !g_sur.stay do return false
	f := &g_sur.frame
	f.draw_n = 0
	here := g_sur.stay ? g_sur.at_home && g_sur.gone < 1 : tid == string(g_sur.tid_buf[:g_sur.tid_len]) && (g_sur.leaving || f.note1 > f.note0) && g_sur.fly < sur_dur() && sur_wanted()
	if !g_sur.got || !here {
		sur_end() // over, or the chat isn't the one on screen any more
		return true
	}
	now := time.tick_now()
	gap := g_sur.pace.last == {} ? 0 : time.duration_seconds(time.tick_diff(g_sur.pace.last, now))
	g_sur.pace.last = now
	if sur_too_slow(&g_sur.pace, gap) && !g_sur.always {
		g_sur.heavy = true // the message is in its place at once
		if g_sur.on {
			sur_end()
			return true
		}
	}
	h := min(dt, 0.05)
	if g_sur.stay { // nobody there: it comes to a stop
		g_sur.calm += h
		g_sur.easy = clamp(g_sur.easy + (g_sur.calm < SUR_CALM ? h / 0.3 : -h / 1.5), 0, 1)
		if g_sur.easy <= 0 do g_sur.pace.last = {}
		g_sur.rise = min(g_sur.rise + h / SUR_HOME_RISE, 1)
		if g_sur.heavy do g_sur.gone = min(g_sur.gone + h / 0.5, 1)
		h *= sur_smooth(g_sur.easy)
	} else if g_sur.up {
		g_sur.rise = min(g_sur.rise + h / SUR_TIMES[g_sur.kind].lead, 1)
		if g_sur.leaving do g_sur.gone = min(g_sur.gone + h / 0.5, 1)
	} else do g_sur.rise = clamp(g_sur.t / SUR_TIMES[g_sur.kind].lead, 0, 1)
	c := &f.common
	c.res = {width, height}
	c.dpr = max(diri_os_pixel_scale(), 1)
	c.sheet = {sheet.x, sheet.y, sheet.w, sheet.h}
	c.sheet_r = skin_sheet_radius(th)
	c.box_r = skin_input_radius(th, COMPOSER_RADIUS)
	c.top = view.y
	g := composer_blur_bg_rgb(th)
	c.ground = {g[0], g[1], g[2], 1}
	fill := skin_input_fill(th, composer_box_fill(th, true))
	c.fill = {fill[0], fill[1], fill[2], 1}
	lum := g[0] * 0.3 + g[1] * 0.59 + g[2] * 0.11
	c.day = lum > 0.5 ? 1 : 0
	c.paper = fill[0] * 0.3 + fill[1] * 0.59 + fill[2] * 0.11 > 0.5 ? 1 : 0
	c.bare = theme_skin(th).chrome_material == .Flat ? 1 : 0
	tm := SUR_TIMES[g_sur.kind]
	age := sur_age()
	c.veil = sur_smooth(g_sur.rise / 0.8) * (1 - sur_smooth(sur_part(age, tm.out, tm.end - 0.03))) * (1 - sur_smooth(g_sur.gone))

	clear(&g_sur.draws)
	clear(&g_sur.inst)
	if g_sur.on && g_sur.typed > 0 && age < 0.3 || g_sur.lift > 0 do g_sur.lift = min(g_sur.lift + h / 0.12, 1)
	sur_step(h)
	c.time = g_sur.clock
	f.draws, f.draw_n = raw_data(g_sur.draws), i32(len(g_sur.draws))
	f.inst, f.inst_n = raw_data(g_sur.inst), i32(len(g_sur.inst))
	if !g_sur.stay && !g_sur.leaving do g_sur.t += h
	g_sur.fly += h
	g_sur.clock += h
	return !g_sur.stay || g_sur.easy > 0
}

// What there is to draw now. On its way down the composer, and all that goes by it, is where it has got to:
// its picture moves with it.
sur_step :: proc(dt: f32) {
	c := &g_sur.frame.common
	c.drop, g_sur.down = {}, {}
	if g_sur.on {
		home, far := g_sur.home, sur_far()
		tall := min(home.h, c.box.w * 1.15) // it is empty, one line: more of them stand out of its top
		d := [2]f32{home.x + home.w * 0.5 - c.box.x - c.box.z * 0.5, home.y + home.h - tall * 0.5 - c.box.y - c.box.w * 0.5} * far
		g_sur.down = d
		c.box.xy += d
		c.box_rect.xy += d
		c.drop.zw = {home.w / max(c.box.z, 1) - 1, tall / max(c.box.w, 1) - 1} * far
	}
	c.eye = {c.box.x + c.box.z * 0.5, c.box.y + c.box.w * 0.5}
	if !g_sur.noted {
		g_sur.note = {c.eye.x - 60, c.eye.y - 20, 120, 40}
		c.mail = {g_sur.note.x, g_sur.note.y, 120, 40}
		c.mail_rect, c.mail_r = c.mail, 16
	}
	if g_sur.noted && !g_sur.up && g_sur.t < 0 do sur_falls_in()
	else do sur_world_frame(dt)
}

// The composer coming down, with the words in it.
@(private = "file")
sur_falls_in :: proc() {
	sur_card(.Card, false)
	at := g_sur.from + (g_sur.start - g_sur.from) * sur_far()
	sur_card(.Card, true, {at.x - g_sur.note.x - g_sur.note.w * 0.5, at.y - g_sur.note.y - g_sur.note.h * 0.5, 0})
}

// The app isn't drawn this frame: something covers all of it (welcome.odin, screensaver.odin).
sur_covered :: proc() {
	if g_sur.on || g_sur.stay do sur_end()
}

// The GPU's side gets what was built, or nothing to draw.
sur_frame_end :: proc() {
	if !g_sur.on && !g_sur.stay do return
	if !g_sur.got || g_sur.noted && g_sur.frame.note1 <= g_sur.frame.note0 || g_sur.frame.draw_n == 0 {
		sur_end()
		return
	}
	diri_os_surprise_frame(&g_sur.frame)
}

// ── Building draws ───────────────────────────────────────────────────────────

sur_smooth :: proc(x: f32) -> f32 {
	v := clamp(x, 0, 1)
	return v * v * (3 - 2 * v)
}
sur_part :: proc(t, a, b: f32) -> f32 { return clamp((t - a) / (b - a), 0, 1) }
sur_lerp :: proc(a, b, t: f32) -> f32 { return a + (b - a) * t }
sur_both :: proc(t: f32) -> f32 { return t < 0.5 ? 4 * t * t * t : 1 - math.pow(2 - 2 * t, 3) / 2 }
sur_damp :: proc(a, b, tau, dt: f32) -> f32 { return b + (a - b) * math.exp(-dt / tau) }
sur_between :: proc(a, b: f32) -> f32 { return a + (b - a) * sur_rand() }

// One draw. `count`: instances already put into g_sur.inst, from `first` on.
sur_put :: proc(p: Sur_Prog, layer: i32, k: [8][4]f32 = {}, verts: i32 = 4, strip := true, first := 0, count := 1, low: i32 = 0) {
	append(&g_sur.draws, Sur_Draw{prog = p, layer = layer, verts = verts, strip = strip ? 1 : 0, first = i32(first), count = i32(count), low = low, k = k})
}

// The composer (note: the message) moved by `at`, turned, scaled; k2 for programs that take more.
sur_card :: proc(p: Sur_Prog, note: bool, at: [3]f32 = {}, turn: [3]f32 = {}, scale: f32 = 1, k2: [4]f32 = {1, -1e6, 0, 0}) {
	if note && !g_sur.noted do return
	sur_put(p, 1, {0 = {at.x, at.y, at.z, scale}, 1 = {turn.x, turn.y, turn.z, note ? 1 : 0}, 2 = k2})
}

sur_spot :: proc(x, y, z, r: f32, c: [4]f32) { append(&g_sur.inst, x, y, z, r, c[0], c[1], c[2], c[3]) }
sur_spots_end :: proc(first: int, body: f32, p := Sur_Prog.Spots, layer: i32 = 1) {
	if n := (len(g_sur.inst) - first) / 8; n > 0 do sur_put(p, layer, {0 = {body, 0, 0, 0}}, first = first, count = n)
}
