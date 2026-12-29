package diri

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

// `diri-odin --bench skins [--png prefix]`: what one frame costs under every built-in skin, on made-up
// sessions, in a 2056x1290 pt window at 130 % zoom on a 2x display (4112x2580 pixels). CPU is this
// thread's time in app_frame; GPU is the command buffer's own time for the frame the window would draw.
// `rest_fps` is how often the app redraws with nobody touching it. `share` lines say what the frame saves when one material is left out of it: the most expensive first.

SKB_W :: f32(1582)
SKB_H :: f32(992)

@(private = "file")
skb_frame :: proc(ev: []Event = nil) -> (cpu_ms: f64, quads: i32, bg: [4]f32, more: bool) {
	qcap: i32
	buf := diri_os_headless_quad_buf(&qcap)
	ime: [4]f32
	dark: bool
	diri_os_headless_frame_tick()
	t0 := idle_thread_cpu_ms()
	more = app_frame(raw_data(ev), i32(len(ev)), SKB_W, SKB_H, 1.0 / 120, buf, qcap, &quads, &bg, &dark, &ime)
	cpu_ms = idle_thread_cpu_ms() - t0
	free_all(context.temp_allocator)
	return
}

@(private = "file")
skb_gpu :: proc(quads: i32, bg: ^[4]f32, reps: int) -> (p50, lo: f64) {
	t: [64]f64
	n := min(reps, len(t))
	for i in 0 ..< n do t[i] = diri_os_headless_frame_gpu_ms(quads, SKB_W, SKB_H, bg)
	slice.sort(t[:n])
	return t[n / 2], t[0]
}

// A material: the quad's kind, and its mode for the skins' own kinds.
@(private = "file")
skb_key :: proc(q: ^Quad) -> int {
	k := int(q.kind + 0.5)
	return k * 100 + (k >= 33 && k <= 37 ? int(q.u0 + 0.5) : 0)
}

@(private = "file")
Skb_Share :: struct {key, n: int, saves: f64}

bench_skins :: proc(png: string) -> int {
	if !diri_os_headless_init(2.0, 1.3) do return 1
	hot_open(40, 5, 120, SKB_W)
	g_ca_marks_force = true
	defer g_ca_marks_force = false
	perf_init(replay = true)
	names := [?]string{"default", "aqua", "win95", "cobalt", "aero", "linen", "blades"}
	order := SKIN_BUILTIN_ORDER
	for id, si in order {
		g_app.skin = id
		themes_bump()
		for view in ([?]string{"chat", "home", "working"}) {
			if view != "home" {
				id := view == "chat" ? "t-long" : "t-stream" // the second is an agent at work, saying nothing yet
				for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == id {select_agent(&g_app, ai); break}
			} else {
				g_app.active_agent = -1
				app_set_active_thread_id(&g_app, "")
			}
			for _ in 0 ..< 400 do if _, _, _, more := skb_frame(); !more do break
			for _ in 0 ..< 60 do _, _, _, _ = skb_frame()

			cpu: [240]f64
			quads: i32
			bg: [4]f32
			// At rest: how many frames a second the app asks for, with the window server playing what it can.
			drawn, fps, last := 0, i32(120), -1000.0
			for t := 0.0; t < 2000; t += 1000.0 / 120 {
				if fps == 0 || t - last < 1000.0 / f64(fps) - 4 do continue
				_, _, _, more := skb_frame()
				drawn += 1
				last = t
				fps = more ? max(1, diri_os_anim_fps()) : 0
			}
			for &c, i in cpu { // the wheel turns under the pointer on a chat, as in real scrolling
				ev := [1]Event{Event{kind = .Scroll, x = SKB_W * 0.6, y = SKB_H * 0.5, dy = (i / 60) % 2 == 0 ? 30 : -30}}
				c, quads, bg, _ = skb_frame(view == "chat" ? ev[:] : nil)
			}
			slice.sort(cpu[:])
			_, _ = skb_gpu(quads, &bg, 20) // warm: the GPU clocks up
			gpu, lo := skb_gpu(quads, &bg, 48)
			fmt.printf(`{{"case":"skins","skin":"%s","view":"%s","cpu_p50_ms":%.3f,"cpu_p95_ms":%.3f,"gpu_p50_ms":%.2f,"gpu_min_ms":%.2f,"quads":%d,"rest_fps":%.0f,"rest_gpu_ms_per_s":%.1f}}` + "\n",
				names[si], view, cpu[120], cpu[228], gpu, lo, quads, f64(drawn) / 2 < 2 ? 0 : f64(drawn) / 2, f64(drawn) / 2 < 2 ? 0 : f64(drawn) / 2 * lo)
			if len(png) > 0 do _ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s-%s-%s.png", png, names[si], view), context.temp_allocator), quads, SKB_W, SKB_H, raw_data(bg[:]))

			qcap: i32
			buf := diri_os_headless_quad_buf(&qcap)
			kept := slice.clone(buf[:quads])
			defer delete(kept)
			shares: [dynamic]Skb_Share
			defer delete(shares)
			next: for &q in kept {
				key := skb_key(&q)
				for &s in shares do if s.key == key {s.n += 1; continue next}
				append(&shares, Skb_Share{key, 1, 0})
			}
			for &s in shares {
				for &q, i in kept {
					buf[i] = q
					if skb_key(&q) == s.key do buf[i].x = 1e6
				}
				_, without := skb_gpu(quads, &bg, 16)
				s.saves = lo - without
			}
			copy(buf[:quads], kept)
			slice.sort_by(shares[:], proc(a, b: Skb_Share) -> bool {return a.saves > b.saves})
			fmt.printf(`  share`)
			for s in shares[:min(5, len(shares))] do fmt.printf("  %d.%d x%d %.2f ms", s.key / 100, s.key % 100, s.n, s.saves)
			fmt.println()
		}
	}
	return 0
}
