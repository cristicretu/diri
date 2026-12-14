package diri

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// VISUAL_TESTS — Unit Tests & Headless Metal Render Verification for PR 5
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
SAMPLE_VISUAL_MARKUP :: `<card title="Release build profile" subtitle="Last 6 commits on main">
<metrics>
  <stat label="Frame time" value="4.2ms" delta="-18%" tone="good" />
  <stat label="Memory" value="48 MB" delta="+2 MB" tone="neutral" />
  <stat label="Cold start" value="112ms" delta="-34ms" tone="good" />
  <stat label="Warnings" value="2" delta="+1" tone="warn" />
</metrics>
<bars title="Time by stage" unit="ms">
  <bar label="Markdown parse" value="0.4" tone="good" />
  <bar label="Text shaping" value="1.9" tone="info" />
  <bar label="Quad upload" value="0.6" tone="good" />
  <bar label="Composite" value="1.3" tone="warn" />
</bars>
<line title="P90 frame latency" unit="ms" labels="Mon,Tue,Wed,Thu,Fri,Sat">
  <series label="Metal" values="5.4,5.1,4.8,4.5,4.3,4.2" tone="info" />
  <series label="Budget" values="8.3,8.3,8.3,8.3,8.3,8.3" tone="neutral" />
</line>
<spark label="Idle wakeups" values="4,3,2,1,0,0" unit="Hz" tone="good" />
<progress label="Test suite" value="94" max="100" tone="good" />
<kv>
  <item key="Target" value="macOS arm64 (Metal 3)" />
  <item key="Renderer" value="Unified Quad Draw_List" />
</kv>
<steps title="Rollout">
  <step label="Compile &amp; unit tests" detail="All 148 suites green" state="done" />
  <step label="Visual QA" detail="Checking light &amp; dark frames" state="active" />
  <step label="Publish release" state="pending" />
</steps>
<flow title="Pipeline">
  <node id="tok" label="Stream" sub="JSONL tokens" tone="info" />
  <node id="prs" label="Parser" sub="Zero-flicker" />
  <node id="gpu" label="GPU Quads" sub="120 Hz Metal" tone="good" />
  <edge from="tok" to="prs" label="chunks" />
  <edge from="prs" to="gpu" label="flat AST" />
</flow>
<compare left="Before" right="After">
  <diff label="RAM overhead" before="142 MB" after="0.4 MB" tone="good" />
  <diff label="First paint" before="210ms" after="4.2ms" tone="good" />
</compare>
<callout tone="info" title="Note">Latency stays under 5ms &lt; 8.3ms frame budget.</callout>
</card>`

@(test)
test_visual_streaming_char_and_chunk_monotonic :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	full := visual_parse(SAMPLE_VISUAL_MARKUP, false, context.temp_allocator)
	testing.expect_value(t, full.title, "Release build profile")
	testing.expect_value(t, full.subtitle, "Last 6 commits on main")
	testing.expect_value(t, len(full.sections), 10)
	testing.expect_value(t, len(full.stats), 4)
	testing.expect_value(t, len(full.bars), 4)
	testing.expect_value(t, len(full.series), 2)
	testing.expect_value(t, len(full.kv_items), 2)
	testing.expect_value(t, len(full.steps), 3)
	testing.expect_value(t, len(full.flow_nodes), 3)
	testing.expect_value(t, len(full.flow_edges), 2)
	testing.expect_value(t, len(full.diffs), 2)

	// Feed character-by-character while streaming=true:
	// - zero panics
	// - monotonic element_cnt growth
	// - zero leaked raw markup (`<bar`, `<stat`, `</callout`) in any rendered string
	prev_elems := 0
	sample := SAMPLE_VISUAL_MARKUP
	for n in 1 ..= len(sample) {
		prefix := sample[:n]
		cur := visual_parse(prefix, true, context.temp_allocator)
		testing.expectf(t, cur.element_cnt >= prev_elems, "monotonic element count at byte %d: %d < %d", n, cur.element_cnt, prev_elems)
		prev_elems = cur.element_cnt

		// Verify no raw tag syntax leaked into titles, labels, values, or callout text
		testing.expect(t, !strings.contains(cur.title, "<"), "no raw tag in title")
		for st in cur.stats {
			testing.expect(t, !strings.contains(st.label, "<") && !strings.contains(st.value, "<"), "no raw tag in stat")
		}
		for b in cur.bars {
			testing.expect(t, !strings.contains(b.label, "<"), "no raw tag in bar")
		}
		for sec in cur.sections {
			if sec.kind == .Callout {
				testing.expect(t, !strings.contains(sec.text, "</cal"), "no partial closing tag in callout")
				testing.expect(t, !strings.contains(sec.text, "</card"), "no closing card tag in callout")
			}
		}
	}

	// Final streamed parse MUST match full parse identically!
	stream_final := visual_parse(SAMPLE_VISUAL_MARKUP, true, context.temp_allocator)
	testing.expect_value(t, stream_final.title, full.title)
	testing.expect_value(t, stream_final.subtitle, full.subtitle)
	testing.expect_value(t, len(stream_final.sections), len(full.sections))
	testing.expect_value(t, stream_final.element_cnt, full.element_cnt)
	testing.expect_value(t, len(stream_final.stats), len(full.stats))
	testing.expect_value(t, len(stream_final.bars), len(full.bars))
	testing.expect_value(t, len(stream_final.series), len(full.series))
	testing.expect_value(t, len(stream_final.points), len(full.points))
	testing.expect_value(t, len(stream_final.flow_nodes), len(full.flow_nodes))
	testing.expect_value(t, len(stream_final.flow_edges), len(full.flow_edges))
	testing.expect_value(t, len(stream_final.diffs), len(full.diffs))
	testing.expect_value(t, stream_final.sections[9].text, full.sections[9].text)
	testing.expect_value(t, full.sections[9].text, "Latency stays under 5ms < 8.3ms frame budget.")

	// Also verify chunk-by-chunk through the full Markdown fence parser (`words_parse`)!
	md_doc := fmt.tprintf("Summary below:\n\n```visual\n%s\n```\n", SAMPLE_VISUAL_MARKUP)
	prev_md_elems := 0
	for n := 1; n <= len(md_doc); n += 13 {
		doc := words_parse(md_doc[:n], true, context.temp_allocator)
		for blk in doc.blocks {
			if blk.kind == .Visual {
				clines := doc.code_lines[blk.line_start : blk.line_start + blk.line_count]
				v := visual_parse_lines(clines, blk.fence_open, context.temp_allocator)
				testing.expect(t, v.element_cnt >= prev_md_elems, "monotonic growth through words_parse")
				prev_md_elems = v.element_cnt
			}
		}
	}
	full_md := words_parse(md_doc, false, context.temp_allocator)
	found_vis := false
	for blk in full_md.blocks {
		if blk.kind == .Visual {
			found_vis = true
			testing.expect(t, !blk.fence_open, "closed fence")
		}
	}
	testing.expect(t, found_vis, "```visual parsed as Words_Block_Kind.Visual")

	// Also verify ```diri-visual alias!
	alias_md := "```diri-visual\n<progress label=\"Build\" value=\"50\" />\n```\n"
	alias_doc := words_parse(alias_md, false, context.temp_allocator)
	testing.expect_value(t, len(alias_doc.blocks), 1)
	testing.expect_value(t, alias_doc.blocks[0].kind, Words_Block_Kind.Visual)
}

@(test)
test_visual_malformed_adversarial_caps_and_entities :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Nested <card> flattening + HTML entity unescaping + single/unquoted attrs
	nested := `<card title="Outer &amp; &quot;Primary&quot;" subtitle='A &lt; B &gt; C &#39;ok&#39;'>
		<card title="Inner should flatten">
			<stat label="Q&amp;A" value="100%" tone=good />
			<bar label="Non-numeric" value="not-a-number" />
			<bar label="With suffix" value="42ms" />
		</card>
		<callout tone="warn" title="Check &amp; Verify">x &lt; 10 &amp;&amp; y &gt; 0</callout>
	</card>`
	d := visual_parse(nested, false, context.temp_allocator)
	testing.expect_value(t, d.title, `Outer & "Primary"`)
	testing.expect_value(t, d.subtitle, `A < B > C 'ok'`)
	testing.expect_value(t, len(d.stats), 1)
	testing.expect_value(t, d.stats[0].label, "Q&A")
	testing.expect_value(t, d.stats[0].tone, Visual_Tone.Good)
	testing.expect_value(t, len(d.bars), 2)
	testing.expect_value(t, d.bars[0].value, f32(0))
	testing.expect_value(t, d.bars[1].value, f32(42))
	// Find callout
	found_co := false
	for sec in d.sections {
		if sec.kind == .Callout {
			found_co = true
			testing.expect_value(t, sec.title, "Check & Verify")
			testing.expect_value(t, sec.text, "x < 10 && y > 0")
		}
	}
	testing.expect(t, found_co, "callout present and unescaped")

	// 2. Unclosed tags / garbage / truncated quotes must never panic or leak
	garbage := `<card title="Partial"><metrics><stat label="OK" value="1" /><stat label="Truncated`
	gd := visual_parse(garbage, true, context.temp_allocator)
	testing.expect_value(t, gd.title, "Partial")
	testing.expect_value(t, len(gd.stats), 1)
	testing.expect_value(t, gd.stats[0].label, "OK")

	// 3. Adversarial huge point count & bar count must cap cleanly without OOM
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `<line title="Flood"><series label="S" values="`)
	for i in 0 ..< 600 {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, "%d", i)
	}
	strings.write_string(&sb, `" /></line><bars>`)
	for i in 0 ..< 100 {
		fmt.sbprintf(&sb, `<bar label="B%d" value="%d" />`, i, i)
	}
	strings.write_string(&sb, `</bars>`)
	cap_doc := visual_parse(strings.to_string(sb), false, context.temp_allocator)
	testing.expect_value(t, cap_doc.series[0].pt_count, VISUAL_PER_POINTS_CAP)
	testing.expect_value(t, cap_doc.sections[1].count, VISUAL_PER_BARS_CAP)
}

@(test)
test_visual_layout_bars_flow_cycles_and_contrast :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Auto-max scaling for <bars>
	bdoc := visual_parse(`<bars><bar label="A" value="15"/><bar label="B" value="60"/><bar label="C" value="30"/></bars>`, false, context.temp_allocator)
	testing.expect_value(t, visual_bars_effective_max(&bdoc, &bdoc.sections[0]), f32(60))

	bdoc_exp := visual_parse(`<bars><bar label="A" value="15" max="100"/><bar label="B" value="60"/></bars>`, false, context.temp_allocator)
	testing.expect_value(t, visual_bars_effective_max(&bdoc_exp, &bdoc_exp.sections[0]), f32(100))

	// 2. Layered DAG flow layout (diamond + cycle + self-loop without infinite loop!)
	cyc := visual_parse(`<flow>
		<node id="a" label="Ingest" />
		<node id="b" label="Parse" />
		<node id="c" label="Validate" />
		<node id="d" label="Emit" />
		<edge from="a" to="b" />
		<edge from="b" to="c" />
		<edge from="c" to="d" />
		<edge from="c" to="a" label="retry" />
		<edge from="b" to="b" label="self" />
	</flow>`, false, context.temp_allocator)
	nodes := cyc.flow_nodes[cyc.sections[0].start : cyc.sections[0].start + cyc.sections[0].count]
	edges := cyc.flow_edges[cyc.sections[0].edge_start : cyc.sections[0].edge_start + cyc.sections[0].edge_count]
	lay := visual_flow_compute_layout(nodes, edges, 560.0, context.temp_allocator)
	testing.expect(t, lay.layer_count >= 2, "layered into multiple columns")
	testing.expect(t, lay.total_w > 0 && lay.total_h > 0, "positive layout dimensions")
	back_cnt := 0
	for b in lay.edge_back do if b do back_cnt += 1
	testing.expect(t, back_cnt >= 2, "cycle edge and self-loop both flagged as back-edges")

	// 3. Measure vs Draw height invariance (even with wide room!)
	th_d := theme_dark()
	th_l := theme_light()
	sm := size_metrics(.Default)
	quads := make([]Quad, 24000)
	defer delete(quads)

	md := fmt.tprintf("```visual\n%s\n```\n", SAMPLE_VISUAL_MARKUP)
	h_meas := words_layout_or_draw_metal(nil, md, false, 0, 0, 600, sm, &th_d, false, "Copy", "Copied", -1, -1, true)
	testing.expect(t, h_meas > 200.0, "substantial positive height for rich visual card")

	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 1400, 2000}}
	h_draw := words_layout_or_draw_metal(&dl, md, false, 120, 20, 600, sm, &th_d, false, "Copy", "Copied", 200, 100, false, nil, nil, Words_Wide{40, 1300})
	testing.expectf(t, abs(h_meas - h_draw) < 0.05, "measure (%v) and draw (%v) heights match exactly", h_meas, h_draw)
	testing.expect(t, dl.count > 20, "emitted GPU quads for visual card")

	// 4. Source/Visual toggle flips height & increments revision (invalidating height caches)
	clines := strings.split_lines(SAMPLE_VISUAL_MARKUP, context.temp_allocator)
	key := visual_block_key(clines)
	rev0 := visual_state_rev()
	testing.expect(t, !visual_show_source_get(key), "defaults to visual mode")
	visual_show_source_toggle(key)
	testing.expect(t, visual_show_source_get(key), "flipped to source mode")
	testing.expect(t, visual_state_rev() > rev0, "revision bumped to invalidate caches")
	visual_show_source_toggle(key) // restore clean default
	testing.expect(t, !visual_show_source_get(key), "flipped back to visual mode")

	// 5. Light & Dark semantic tone color contrast sanity against surface[2]
	check_theme_contrast :: proc(t: ^testing.T, th: ^Theme, name: string) {
		bg_base := th.dark ? rgba_hex(0x0F0F10) : rgba_hex(0xF2F2F4)
		surf := color_over(surface_color(th, 2), bg_base)
		tones := [?]Visual_Tone{.Good, .Warn, .Bad, .Info, .Neutral}
		for tn in tones {
			c := visual_tone_color(tn, th)
			cr := contrast_ratio(c, surf)
			testing.expectf(t, cr >= 3.5, "%s theme tone %v contrast %.2f < 3.5", name, tn, cr)
		}
	}
	check_theme_contrast(t, &th_d, "Dark")
	check_theme_contrast(t, &th_l, "Light")
}

@(test)
test_visual_prompt_compact_and_wired :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Guide stays compact (< 900 bytes) and teaches core tags + restraint
	p := visual_prompt_text()
	testing.expectf(t, len(p) > 200 && len(p) < VISUAL_PROMPT_MAX_BYTES, "guide size %d bytes must be < %d", len(p), VISUAL_PROMPT_MAX_BYTES)
	for must in ([?]string{"```visual", "<card", "<metrics>", "<bars", "<line", "<spark", "<progress", "<kv>", "<steps>", "<flow>", "<compare", "<callout"}) {
		testing.expectf(t, strings.contains(p, must), "visual guide mentions %s", must)
	}

	// 2. Zero provider system/developer prompt injection (preserves KV prompt caches & user config)
	cl := model_spec_by_id("claude-opus-5-5")
	cl_argv := build_provider_argv(cl, "", "hi", context.temp_allocator, nil, nil, true)
	for a in cl_argv {
		if a != nil do testing.expect(t, string(a) != "--append-system-prompt", "Claude must not inject --append-system-prompt")
	}
	cx := model_spec_by_id("codex")
	cx_argv := build_provider_argv(cx, "", "hi", context.temp_allocator)
	for a in cx_argv {
		if a != nil do testing.expect(t, !strings.has_prefix(string(a), "developer_instructions="), "Codex must not clobber developer_instructions")
	}

	// 3. Exposed via cache-stable MCP prefix + on-demand `diri://visual-guide` MCP resource
	//    (zero extra tokens added to `tools/list`, preserving Diri's <4600-token prefix budget).
	init_json := mcp_build_initialize_result_json("2025-06-18", context.temp_allocator)
	v, err := json.parse(transmute([]u8)init_json, allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	instr := json_obj_str(v.(json.Object), "instructions", "")
	testing.expect(t, strings.contains(instr, "```visual"), "MCP instructions mention ```visual")
	testing.expect(t, strings.contains(instr, "diri://visual-guide"), "MCP instructions reference diri://visual-guide")
	testing.expectf(t, len(instr) < 480, "MCP instructions compact (%d < 480)", len(instr))

	srv: Mcp_Server
	list_reply, has_list := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":6,"method":"resources/list"}`, context.temp_allocator)
	testing.expect(t, has_list && strings.contains(list_reply, "diri://visual-guide"), "resources/list exposes diri://visual-guide")

	read_reply, has_read := mcp_handle_jsonrpc_line(&srv, `{"jsonrpc":"2.0","id":7,"method":"resources/read","params":{"uri":"diri://visual-guide"}}`, context.temp_allocator)
	testing.expect(t, has_read && strings.contains(read_reply, "```visual") && strings.contains(read_reply, "<metrics>"), "resources/read returns full visual syntax on demand")
}

// ── Headless Metal Visual Screenshot Harness (`--render-visual OUT`) ─────────
// Renders `dark.png`, `light.png`, and `hover.png` using real app_frame + Metal.
// Writes strictly under `OUT/home` (never touches real `~/.diri-odin`).

@(private = "file")
VISUAL_DEMO_REPLY :: "Here is the profile from the latest build.\n\n```visual\n" + SAMPLE_VISUAL_MARKUP + "\n```\n\nThe p90 frame time stays comfortably under the 120 Hz budget."

visual_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-visual: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	visual_render_fixture(home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-visual: Metal unavailable")
		return 1
	}
	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	g_welcome_headless = true
	app_init()
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_themes.builtin_auto = false
	g_app.sidebar_open = false
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		if string(a.id_buf[:a.id_len]) == "t-vis-1" do select_agent(&g_app, i)
	}

	render_snap :: proc(quads: [^]Quad, cap: i32, out, name: string, w, h: f32, dark_mode: bool, evs: []Event = nil, settle_frames := 20) {
		g_app.dark_mode = dark_mode
		qc: i32
		bg: [4]f32
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(evs), i32(len(evs)), w, h, 1.0 / 60, quads, cap, &qc, &bg, &dark, &ime)
		for _ in 0 ..< settle_frames {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, w, h, 1.0 / 60, quads, cap, &qc, &bg, &dark, &ime)
		}
		path := fmt.tprintf("%s/%s.png", out, name)
		if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, w, h, &bg[0]) {
			fmt.eprintln("render-visual failed:", path)
		}
	}

	// 1. Full rich visual card in Dark & Light themes (fits user prompt + full card + closing line cleanly)
	render_snap(quads, cap, out, "dark", 1040, 1460, true)
	render_snap(quads, cap, out, "light", 1040, 1460, false)

	// 2. Interactive hover state (line chart crosshair + floating tooltip readout + quiet Source/Copy buttons)
	render_snap(quads, cap, out, "hover_dark", 1040, 1460, true, {Event{kind = .Mouse_Move, x = 640, y = 525}})
	render_snap(quads, cap, out, "hover_light", 1040, 1460, false, {Event{kind = .Mouse_Move, x = 640, y = 525}})

	// 3. Source toggle state (flip to raw markup showing the "Visual" button + "Copy")
	clines := strings.split_lines(SAMPLE_VISUAL_MARKUP, context.temp_allocator)
	vkey := visual_block_key(clines)
	visual_show_source_toggle(vkey)
	render_snap(quads, cap, out, "source_dark", 1040, 1080, true, {Event{kind = .Mouse_Move, x = 640, y = 260}})
	render_snap(quads, cap, out, "source_light", 1040, 1080, false, {Event{kind = .Mouse_Move, x = 640, y = 260}})
	visual_show_source_toggle(vkey) // restore Visual mode

	// 4. Mid-turn streaming state (fence still open + trailing half-typed `<bar label="Composite" val` buffered silently!)
	tidx := store_find_thread(&g_app.client.state, "t-vis-1")
	if tidx >= 0 {
		th := &g_app.client.state.threads[tidx]
		orig := th.messages[1].text
		th.running = true

		// Mid-stream snapshot: metrics + 3 bars + partial 4th bar (zero raw `<bar` flash!)
		sample_str := SAMPLE_VISUAL_MARKUP
		mid_cut := strings.index(sample_str, `label="Composite"`)
		if mid_cut > 0 {
			partial := fmt.aprintf("Here is the profile from the latest build.\n\n```visual\n%slabel=\"Compo", sample_str[:mid_cut])
			th.messages[1].text = partial
			sync_app_from_daemon(&g_app)
			render_snap(quads, cap, out, "stream_dark", 1040, 820, true, {Event{kind = .Mouse_Move, x = -10, y = -10}}, 8)
			render_snap(quads, cap, out, "stream_light", 1040, 820, false, {Event{kind = .Mouse_Move, x = -10, y = -10}}, 8)
			delete(partial)
		}

		// Multi-frame streaming progression for GIF capture (zero-flicker token-by-token build-up)
		if slice.contains(args, "gif") {
			cuts := [?]string{
				`tone="good" />`,
				`</metrics>`,
				`label="Text shaping"`,
				`</bars>`,
				`</line>`,
				`</steps>`,
				`</flow>`,
				`</compare>`,
				`</card>`,
			}
			fi := 0
			for marker in cuts {
				pos := strings.index(sample_str, marker)
				if pos < 0 do continue
				end := pos + len(marker)
				// Also include a half-typed trailing token on intermediate frames to prove zero raw flash!
				is_last := (marker == `</card>`)
				frag := is_last ? VISUAL_DEMO_REPLY : fmt.aprintf("Here is the profile from the latest build.\n\n```visual\n%s\n<bar lab", sample_str[:end])
				th.messages[1].text = frag
				th.running = !is_last
				sync_app_from_daemon(&g_app)
				nb: [32]u8
				fname := fmt.bprintf(nb[:], "stream_f%02d", fi)
				render_snap(quads, cap, out, fname, 1040, 1460, true, {Event{kind = .Mouse_Move, x = -10, y = -10}}, 6)
				if !is_last do delete(frag)
				fi += 1
			}
		}

		th.messages[1].text = orig
		th.running = false
	}
	return 0
}

@(private = "file")
visual_render_fixture :: proc(home: string) {
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(path) do return
	wave_fixture(home)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	if !store_state_load(path, &st) do return
	now := now_unix_ms() / 1000
	t := Store_Thread{
		id         = strings.clone("t-vis-1"),
		kind       = strings.clone("chat"),
		group_idx  = 1,
		title      = strings.clone("Build profile"),
		cwd        = fmt.aprintf("%s/code/website", home),
		updated_at = now - 30,
		live_from  = -1,
	}
	append(&t.messages, Store_Message{from_user = true, text = strings.clone("Show me the frame latency and rollout status for this release."), started_at = now - 120})
	append(&t.messages, Store_Message{text = strings.clone(VISUAL_DEMO_REPLY), started_at = now - 90, worked_secs = 12})
	append(&st.threads, t)
	_ = store_state_save_atomic(path, &st)
}
