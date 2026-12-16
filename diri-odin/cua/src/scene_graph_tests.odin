package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
sg_test_call :: proc(ctx: ^Mcp_Context, tool: string, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	return mcp_dispatch_tool(ctx, tool, val.(json.Object), context.temp_allocator)
}

@(test)
test_scene_graph_multirow_table_disambiguation :: proc(t: ^testing.T) {
	// 8 identical "Seguir" buttons in a TikTok Usuarios list (mirrored iPhone OCR).
	handles := [8]string{
		"ana_designs",
		"carlos_dev",
		"marta_vlogs",
		"silvia_camachoo",
		"diego_photo",
		"lucia_music",
		"pablo_fit",
		"elena_studio",
	}

	nodes := make([dynamic]Ui_Node, 0, 16, context.temp_allocator)
	for h, i in handles {
		row_y := f32(0.14) + f32(i) * f32(0.08)
		append(&nodes, Ui_Node{
			role      = .Static_Text,
			label     = h,
			bounds    = Rect{x = 0.16, y = row_y, w = 0.34, h = 0.036},
			flags     = {.Enabled, .Ocr_Derived},
			native_id = u64(10 + i),
		})
		append(&nodes, Ui_Node{
			role      = .Button,
			label     = "Seguir",
			bounds    = Rect{x = 0.70, y = row_y, w = 0.20, h = 0.036},
			flags     = {.Enabled, .Ocr_Derived},
			native_id = u64(100 + i),
		})
	}

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer {
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	registry_add_mock(&reg, "mock:tiktok_users", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", nodes[:])

	// Click ONLY the "Seguir" button on the exact same row as "silvia_camachoo" (row index 3 -> native_id 103).
	payload, is_err := sg_test_call(
		&ctx,
		"cua_act",
		`{"surface":"mock:tiktok_users","actions":[{"op":"click","name":"Seguir|Follow","same_row_as":"silvia_camachoo"}]}`,
	)
	testing.expect(t, !is_err, payload)
	testing.expect(t, strings.contains(payload, `"executed":1`), payload)

	m := registry_find_mock(&reg, "mock:tiktok_users")
	testing.expect(t, m != nil)
	for mn in m.nodes {
		if mn.native_id == 103 {
			testing.expect_value(t, mn.value, "clicked")
		} else if mn.native_id >= 100 && mn.native_id < 108 {
			testing.expect_value(t, mn.value, "")
		}
	}

	// Verify OCR confusable matching in `same_row_as` ("si1via_camacho0" matches "silvia_camachoo").
	snap := session_curr_snapshot(session_find_by_surface(&sm, "mock:tiktok_users"))
	g := scene_graph_from_snapshot(snap, context.temp_allocator)
	hit, hok := scene_graph_query(&g, Scene_Query{
		name    = "Seguir|Follow",
		spatial = Spatial_Anchor{same_row_as = "si1via_camacho0"},
	})
	testing.expect(t, hok, "confusable handle in same_row_as must resolve")
	testing.expect(t, abs(hit.node.center_y - (f32(0.14) + 3.0 * f32(0.08) + 0.018)) < 0.005)
	testing.expect_value(t, hit.node.modality, Scene_Modality.Ocr)

	// Live TikTok 3-line card geometry regression:
	// Handle sits on line 1 (y=0.258), display name + "Seguir" pill sit centered on line 2 (y=0.278),
	// follower stats ("seguidores") sit on line 3 (y=0.299); search bar has "ugc creator"; another row has "Charaabi".
	cg: Scene_Graph
	scene_graph_init(&cg, "mirror:140808", .Iphone_Mirror, 16, context.temp_allocator)
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.20, 0.105, 0.30, 0.015}, modality = .Ocr, role = .Button, label = "ugc creator", num_ref = 2, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.26, 0.251, 0.22, 0.014}, modality = .Ocr, role = .Button, label = "charlotte.ugc", num_ref = 8, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.26, 0.271, 0.30, 0.014}, modality = .Ocr, role = .Button, label = "Charlotte | UGC creator", num_ref = 9, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.69, 0.271, 0.08, 0.014}, modality = .Ocr, role = .Button, label = "Seguir", num_ref = 10, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.26, 0.292, 0.38, 0.014}, modality = .Ocr, role = .Button, label = "119.7 mil seguidores • 1.3 mill....", num_ref = 11, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.26, 0.327, 0.20, 0.014}, modality = .Ocr, role = .Button, label = "cscorza.ugc", num_ref = 13, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.69, 0.347, 0.08, 0.014}, modality = .Ocr, role = .Button, label = "Seguir", num_ref = 14, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.26, 0.878, 0.32, 0.014}, modality = .Ocr, role = .Button, label = "Imen Charaabi | UGC creator", num_ref = 41, interactive = true})
	_, _ = scene_graph_add_node(&cg, Scene_Node{bounds = {0.69, 0.878, 0.08, 0.014}, modality = .Ocr, role = .Button, label = "Seguir", num_ref = 43, interactive = true})

	m_c1 := scene_graph_query_all(&cg, Scene_Query{name = "Seguir|Follow", spatial = Spatial_Anchor{same_row_as = "charlotte.ugc"}}, 8, context.temp_allocator)
	testing.expect_value(t, len(m_c1), 1)
	if len(m_c1) > 0 do testing.expect_value(t, m_c1[0].node.num_ref, 10)

	m_c2 := scene_graph_query_all(&cg, Scene_Query{name = "Seguir|Follow", spatial = Spatial_Anchor{same_row_as = "cscorza.ugc"}}, 8, context.temp_allocator)
	testing.expect_value(t, len(m_c2), 1)
	if len(m_c2) > 0 do testing.expect_value(t, m_c2[0].node.num_ref, 14)

	m_c3 := scene_graph_query_all(&cg, Scene_Query{name = "Seguir|Follow", spatial = Spatial_Anchor{same_row_as = "Charlotte"}}, 8, context.temp_allocator)
	testing.expect_value(t, len(m_c3), 1)
	if len(m_c3) > 0 do testing.expect_value(t, m_c3[0].node.num_ref, 10)

	m_c4 := scene_graph_query_all(&cg, Scene_Query{name = "Seguir|Follow", spatial = Spatial_Anchor{same_row_as = "Charlotte | UGC creator"}}, 8, context.temp_allocator)
	testing.expect_value(t, len(m_c4), 1)
	if len(m_c4) > 0 do testing.expect_value(t, m_c4[0].node.num_ref, 10)

	// "Seguir" must NEVER match "119.7 mil seguidores" even under `near`.
	m_near := scene_graph_query_all(&cg, Scene_Query{name = "Seguir|Follow", spatial = Spatial_Anchor{near = "charlotte.ugc"}}, 8, context.temp_allocator)
	testing.expect(t, len(m_near) >= 1 && m_near[0].node.num_ref == 10 && m_near[0].node.label == "Seguir", "near Seguir must never match seguidores")
}

@(test)
test_scene_graph_all_predicates_scoring_and_tiebreaking :: proc(t: ^testing.T) {
	g: Scene_Graph
	scene_graph_init(&g, "win:4201", .Desktop_Window, 32, context.temp_allocator)

	// Row 1: Invoice #402 with Left checkbox, closer Edit button, further Delete button
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.04, 0.20, 0.04, 0.04}, modality = .Ax, role = .Checkbox, label = "Select 402", num_ref = 1, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.10, 0.20, 0.04, 0.04}, modality = .Ax, role = .Checkbox, label = "Pin 402", num_ref = 2, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.20, 0.20, 0.20, 0.04}, modality = .Ax, role = .Static_Text, label = "Invoice #402", num_ref = 3, interactive = false,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.48, 0.20, 0.09, 0.04}, modality = .Ax, role = .Button, label = "Edit", num_ref = 4, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.66, 0.20, 0.09, 0.04}, modality = .Ax, role = .Button, label = "Delete", num_ref = 5, interactive = true,
	})

	// Form column: Subject label with closer input below, further textarea below, and header/button above
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.10, 0.34, 0.22, 0.035}, modality = .Ax, role = .Button, label = "Add Recipient", num_ref = 6, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.10, 0.38, 0.22, 0.025}, modality = .Ax, role = .Static_Text, label = "Compose Header", num_ref = 14, interactive = false,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.10, 0.42, 0.14, 0.03}, modality = .Ax, role = .Static_Text, label = "Subject", num_ref = 7, interactive = false,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.10, 0.46, 0.45, 0.04}, modality = .Ax, role = .Text_Field, label = "Subject input", num_ref = 8, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.10, 0.56, 0.45, 0.12}, modality = .Ax, role = .Text_Field, label = "Body input", num_ref = 9, interactive = true,
	})
	// Side column input (not aligned under Subject)
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.72, 0.45, 0.22, 0.04}, modality = .Ax, role = .Text_Field, label = "Sidebar search", num_ref = 10, interactive = true,
	})

	// Modal container for `inside` test vs outer button with identical label
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.58, 0.62, 0.36, 0.30}, modality = .Ax, role = .Dialog, label = "Confirm Archive", num_ref = 11, interactive = false,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.66, 0.80, 0.18, 0.05}, modality = .Ax, role = .Button, label = "Confirm", num_ref = 12, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.12, 0.80, 0.18, 0.05}, modality = .Ax, role = .Button, label = "Confirm", num_ref = 13, interactive = true,
	})

	// 1. right_of prefers closest horizontally (Edit @4 over Delete @5), nth=1 picks Delete @5
	m_r0, ok_r0 := scene_graph_query(&g, Scene_Query{role = "btn", spatial = Spatial_Anchor{right_of = "Invoice #402"}})
	testing.expect(t, ok_r0 && m_r0.node.num_ref == 4 && m_r0.node.label == "Edit", "right_of must pick closest button horizontally")

	m_r1, ok_r1 := scene_graph_query(&g, Scene_Query{role = "btn", nth = 1, spatial = Spatial_Anchor{right_of = "Invoice #402"}})
	testing.expect(t, ok_r1 && m_r1.node.num_ref == 5 && m_r1.node.label == "Delete", "right_of nth=1 must pick second closest button")

	// 2. left_of prefers closest horizontally (Pin 402 @2 over Select 402 @1)
	m_l0, ok_l0 := scene_graph_query(&g, Scene_Query{role = "check", spatial = Spatial_Anchor{left_of = "Invoice #402"}})
	testing.expect(t, ok_l0 && m_l0.node.num_ref == 2 && m_l0.node.label == "Pin 402", "left_of must pick closest checkbox horizontally")

	// 3. below prefers closest vertically in aligned column (Subject input @8 over Body @9, ignoring Sidebar @10)
	m_b0, ok_b0 := scene_graph_query(&g, Scene_Query{role = "input", spatial = Spatial_Anchor{below = "Subject"}})
	testing.expect(t, ok_b0 && m_b0.node.num_ref == 8 && m_b0.node.label == "Subject input", "below must pick closest vertically aligned input")

	// 4. above picks closest vertically above Subject (Add Recipient @6 over further Pin 402 @2, and text Compose Header @14 with role="text")
	m_a0, ok_a0 := scene_graph_query(&g, Scene_Query{spatial = Spatial_Anchor{above = "Subject"}})
	testing.expect(t, ok_a0 && m_a0.node.num_ref == 6, "above must pick closest interactive control directly above Subject")

	m_at, ok_at := scene_graph_query(&g, Scene_Query{role = "text", spatial = Spatial_Anchor{above = "Subject"}})
	testing.expect(t, ok_at && m_at.node.num_ref == 14, "above with role=text must pick Compose Header directly above Subject")

	// 5. inside disambiguates modal Confirm (@12) from outer Confirm (@13)
	m_in, ok_in := scene_graph_query(&g, Scene_Query{role = "btn", name = "Confirm", spatial = Spatial_Anchor{inside = "Confirm Archive"}})
	testing.expect(t, ok_in && m_in.node.num_ref == 12, "inside must select only the Confirm button inside the dialog")

	// 6. near picks nearest Euclidean candidate and respects near_radius cutoff
	m_nr, ok_nr := scene_graph_query(&g, Scene_Query{role = "input", spatial = Spatial_Anchor{near = "Subject"}})
	testing.expect(t, ok_nr && m_nr.node.num_ref == 8, "near must pick closest Euclidean input")

	_, ok_nr_tight := scene_graph_query(&g, Scene_Query{role = "btn", spatial = Spatial_Anchor{near = "Subject", near_radius = 0.05}})
	testing.expect(t, !ok_nr_tight, "near with tight near_radius must reject distant buttons")
}

@(test)
test_scene_graph_multimodal_fusion_and_iou_deduplication :: proc(t: ^testing.T) {
	// 1. Verify exact IoU math
	a := Rect{0.10, 0.20, 0.20, 0.10}
	b := Rect{0.11, 0.205, 0.20, 0.10} // heavy overlap (IoU > 0.8)
	c := Rect{0.50, 0.20, 0.20, 0.10}  // disjoint (IoU == 0)
	testing.expect(t, scene_rect_iou(a, b) > 0.75, "heavily overlapping boxes must exceed 0.55 IoU")
	testing.expect(t, scene_rect_iou(a, c) == 0, "disjoint boxes must have 0 IoU")

	// 2. Build snapshot combining AX, OCR, and Mirror Visual Control Grounding v2 nodes
	snap := Ui_Snapshot{
		seq        = 1,
		surface_id = "mirror:982",
		kind       = .Iphone_Mirror,
		title      = "Device Hub",
		url_or_app = "Device Hub",
		nodes      = []Ui_Node{
			// AX button (unlabeled icon button) at (0.80, 0.42, 0.06, 0.05)
			{ref = 1, role = .Button, label = "", bounds = {0.80, 0.42, 0.06, 0.05}, flags = {.Enabled}},
			// OCR row label "Draft #3"
			{ref = 2, role = .Button, label = "Draft #3", bounds = {0.14, 0.42, 0.34, 0.05}, flags = {.Enabled, .Ocr_Derived}},
			// Visual Grounding v2 synthetic controls
			{ref = 3, role = .Text_Field, label = "Composer", bounds = {0.12, 0.86, 0.66, 0.06}, flags = {.Enabled, .Ocr_Derived}},
			{ref = 4, role = .Button, label = "Send", bounds = {0.82, 0.86, 0.09, 0.06}, flags = {.Enabled, .Ocr_Derived}},
			{ref = 5, role = .Button, label = "top-right icon", bounds = {0.84, 0.08, 0.08, 0.05}, flags = {.Enabled, .Ocr_Derived}},
			{ref = 6, role = .Button, label = "tab-bar icon 3", bounds = {0.46, 0.94, 0.08, 0.04}, flags = {.Enabled, .Ocr_Derived}},
			// Small OCR placeholder "Message" inside wide Composer (IoU < 0.55 -> kept distinct!)
			{ref = 7, role = .Static_Text, label = "Message", bounds = {0.16, 0.875, 0.16, 0.03}, flags = {.Enabled, .Ocr_Derived}},
		},
	}

	g := scene_graph_from_snapshot(&snap, context.temp_allocator)
	testing.expect_value(t, len(g.nodes), 7)
	testing.expect_value(t, g.nodes[0].modality, Scene_Modality.Ax)
	testing.expect_value(t, g.nodes[1].modality, Scene_Modality.Ocr)
	testing.expect_value(t, g.nodes[2].modality, Scene_Modality.Visual_Cv)
	testing.expect_value(t, g.nodes[3].modality, Scene_Modality.Visual_Cv)
	testing.expect_value(t, g.nodes[4].modality, Scene_Modality.Visual_Cv)
	testing.expect_value(t, g.nodes[5].modality, Scene_Modality.Visual_Cv)
	testing.expect_value(t, g.nodes[6].modality, Scene_Modality.Ocr)

	// 3. Merge Reflex ANE detections:
	//    - One overlapping the unlabeled AX icon button (IoU >= 0.55) -> deduplicates AND enriches label with "trash"!
	//    - One distinct pixel-only "gear" icon -> added as a new .Reflex_Ane node!
	_, dup_trash := scene_graph_merge_reflex_box(&g, "trash", 0.83, 0.445, Rect{0.802, 0.422, 0.058, 0.048}, .Button, 0.93, context.temp_allocator)
	testing.expect(t, dup_trash, "overlapping Reflex ANE box (IoU >= 0.55) must deduplicate with AX node")
	testing.expect_value(t, len(g.nodes), 7)
	testing.expect_value(t, g.nodes[0].modality, Scene_Modality.Ax)
	testing.expect_value(t, g.nodes[0].label, "trash")
	testing.expect_value(t, g.nodes[0].ref, "@1")

	batch_hits := [2]Reflex_Batch_Hit{
		{prompt = "Send", x = 0.865, y = 0.89, confidence = 0.91, margin = 0.35}, // overlaps Visual_Cv Send
		{prompt = "gear", x = 0.14,  y = 0.09, confidence = 0.89, margin = 0.28}, // new distinct icon
	}
	added_b, deduped_b := scene_graph_merge_reflex_hits(&g, batch_hits[:], 0.085, 0.055, context.temp_allocator)
	testing.expect_value(t, deduped_b, 1)
	testing.expect_value(t, added_b, 1)
	testing.expect_value(t, len(g.nodes), 8)

	// 4. Query `icon: "trash"` + `same_row_as: "Draft #3"` resolves the enriched AX @1 node!
	m_trash, ok_trash := scene_graph_query(&g, Scene_Query{
		spatial = Spatial_Anchor{icon = "trash", same_row_as = "Draft #3"},
	})
	testing.expect(t, ok_trash && m_trash.node.num_ref == 1, "icon:'trash' same_row_as:'Draft #3' must resolve @1")

	// 5. Query Visual CV `icon: "top-right icon"` and Reflex ANE `icon: "settings"` (alias for "gear")!
	m_tri, ok_tri := scene_graph_query(&g, Scene_Query{spatial = Spatial_Anchor{icon = "top-right icon"}})
	testing.expect(t, ok_tri && m_tri.node.num_ref == 5 && m_tri.node.modality == .Visual_Cv)

	m_gear, ok_gear := scene_graph_query(&g, Scene_Query{spatial = Spatial_Anchor{icon = "settings"}})
	testing.expect(t, ok_gear && m_gear.node.modality == .Reflex_Ane && m_gear.node.label == "gear")

	// 6. Browser DOM JSON fusion + icon alias ("trash" matches DOM aria-label "Delete")
	dom_json := `[` +
		`{"ref":"e1","role":"text","label":"Draft #3","value":"","x":0.10,"y":0.30,"w":0.25,"h":0.04,"i":false},` +
		`{"ref":"e2","role":"button","label":"Delete","value":"","x":0.78,"y":0.30,"w":0.05,"h":0.04,"i":true},` +
		`{"ref":"e3","role":"text","label":"Draft #4","value":"","x":0.10,"y":0.40,"w":0.25,"h":0.04,"i":false},` +
		`{"ref":"e4","role":"button","label":"Delete","value":"","x":0.78,"y":0.40,"w":0.05,"h":0.04,"i":true}` +
	`]`
	dg, dok := scene_graph_from_dom_nodes_json("tab:dom1", dom_json, context.temp_allocator)
	testing.expect(t, dok && len(dg.nodes) == 4)
	m_dom, ok_dom := scene_graph_query(&dg, Scene_Query{
		spatial = Spatial_Anchor{icon = "trash", same_row_as = "Draft #3"},
	})
	testing.expect(t, ok_dom && m_dom.node.sref == "e2" && m_dom.node.ref == "@e2" && m_dom.node.modality == .Dom)
}

@(test)
test_scene_graph_relational_drag_destination_placement :: proc(t: ^testing.T) {
	g: Scene_Graph
	scene_graph_init(&g, "win:canvas", .Desktop_Window, 16, context.temp_allocator)
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.10, 0.30, 0.14, 0.08}, modality = .Ax, role = .Button, label = "Card A", num_ref = 1, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.40, 0.30, 0.16, 0.08}, modality = .Ax, role = .Button, label = "Auth Service", num_ref = 2, interactive = true,
	})
	_, _ = scene_graph_add_node(&g, Scene_Node{
		bounds = {0.62, 0.14, 0.28, 0.64}, modality = .Ax, role = .Dialog, label = "In Progress", num_ref = 3, interactive = false,
	})

	src_box := Rect{0.10, 0.30, 0.14, 0.08}

	// to_right_of: lands strictly right of Auth Service's right edge (0.56), aligned vertically (0.34)
	lr := scene_graph_drag_landing(&g, Drag_Destination_Anchor{to_right_of = "Auth Service"}, src_box)
	testing.expect(t, lr.ok && lr.x > 0.56 && lr.x <= 0.98 && abs(lr.y - 0.34) < 0.005, "to_right_of must land cleanly beside right edge")

	// to_left_of: lands strictly left of Auth Service's left edge (0.40), aligned vertically
	ll := scene_graph_drag_landing(&g, Drag_Destination_Anchor{to_left_of = "Auth Service"}, src_box)
	testing.expect(t, ll.ok && ll.x < 0.40 && ll.x >= 0.02 && abs(ll.y - 0.34) < 0.005, "to_left_of must land cleanly beside left edge")

	// to_below: lands strictly below Auth Service's bottom edge (0.38), aligned horizontally (0.48)
	lb := scene_graph_drag_landing(&g, Drag_Destination_Anchor{to_below = "Auth Service"}, src_box)
	testing.expect(t, lb.ok && lb.y > 0.38 && abs(lb.x - 0.48) < 0.005, "to_below must land cleanly below bottom edge")

	// to_above: lands strictly above Auth Service's top edge (0.30), aligned horizontally (0.48)
	la := scene_graph_drag_landing(&g, Drag_Destination_Anchor{to_above = "Auth Service"}, src_box)
	testing.expect(t, la.ok && la.y < 0.30 && abs(la.x - 0.48) < 0.005, "to_above must land cleanly above top edge")

	// to_inside: lands strictly inside "In Progress" container center (0.76, 0.46)
	li := scene_graph_drag_landing(&g, Drag_Destination_Anchor{to_inside = "In Progress"}, src_box)
	testing.expect(t, li.ok && abs(li.x - 0.76) < 0.005 && abs(li.y - 0.46) < 0.005, "to_inside must land at container center")

	// End-to-end `cua_act` relational drag: `{"op":"drag","from_name":"Card A","to_right_of":"Auth Service"}`
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer {
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	mock_nodes := [2]Ui_Node{
		{role = .Button, label = "Card A", bounds = {0.10, 0.30, 0.14, 0.08}, flags = {.Enabled}, native_id = 1},
		{role = .Button, label = "Auth Service", bounds = {0.40, 0.30, 0.16, 0.08}, flags = {.Enabled}, native_id = 2},
	}
	registry_add_mock(&reg, "mock:canvas_drag", .Mock_Surface, "Canvas", "com.diri.Canvas", mock_nodes[:])

	dp, derr := sg_test_call(
		&ctx,
		"cua_act",
		`{"surface":"mock:canvas_drag","actions":[{"op":"drag","from_name":"Card A","to_right_of":"Auth Service"}]}`,
	)
	testing.expect(t, !derr, dp)
	testing.expect(t, strings.contains(dp, `"executed":1`), dp)
	testing.expect(t, len(sm.motion_log) > 0, "drag must emit motion telemetry")
	last_ev := sm.motion_log[len(sm.motion_log) - 1]
	testing.expect_value(t, last_ev.kind, Motion_Kind.Drag)
	testing.expect(t, last_ev.to_x > 0.56 && abs(last_ev.to_y - 0.34) < 0.005, "recorded drag landing must sit right of Auth Service")
}

@(test)
test_scene_graph_skill_param_interpolation_and_cua_find :: proc(t: ^testing.T) {
	root := fmt.tprintf("%s/diri-cua-sg-skill-test-%d", cua_tmp_dir(), os.get_pid())
	skills_rm_rf(root)

	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&eng, root)
	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &eng}
	defer {
		delete(ctx.last_surface)
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
		skills_rm_rf(root)
	}

	nodes := [8]Ui_Node{
		{role = .Static_Text, label = "alex_creator",    bounds = {0.12, 0.16, 0.30, 0.04}, flags = {.Enabled, .Ocr_Derived}, native_id = 1},
		{role = .Button,      label = "Seguir",          bounds = {0.72, 0.16, 0.18, 0.04}, flags = {.Enabled, .Ocr_Derived}, native_id = 2},
		{role = .Static_Text, label = "silvia_camachoo", bounds = {0.12, 0.26, 0.30, 0.04}, flags = {.Enabled, .Ocr_Derived}, native_id = 3},
		{role = .Button,      label = "Seguir",          bounds = {0.72, 0.26, 0.18, 0.04}, flags = {.Enabled, .Ocr_Derived}, native_id = 4},
		{role = .Static_Text, label = "Subject",         bounds = {0.12, 0.42, 0.14, 0.03}, flags = {.Enabled}, native_id = 5},
		{role = .Text_Field,  label = "Subject field",   bounds = {0.12, 0.46, 0.56, 0.04}, flags = {.Enabled, .Editable}, native_id = 6},
		{role = .Static_Text, label = "Invoice #402",    bounds = {0.12, 0.58, 0.22, 0.04}, flags = {.Enabled}, native_id = 7},
		{role = .Button,      label = "Pay",             bounds = {0.50, 0.58, 0.12, 0.04}, flags = {.Enabled}, native_id = 8},
	}
	registry_add_mock(&reg, "mock:sg_all", .Mock_Surface, "Device Hub", "com.apple.dt.Devices", nodes[:])

	// 1. `cua_find` spatial query returns matched `@ref` with modality & distance score
	fp, ferr := sg_test_call(
		&ctx,
		"cua_find",
		`{"surface":"mock:sg_all","find":"Seguir|Follow","same_row_as":"silvia_camachoo"}`,
	)
	testing.expect(t, !ferr, fp)
	testing.expect(t, strings.contains(fp, "@4"), fp)
	testing.expect(t, strings.contains(fp, "modality=ocr"), fp)
	testing.expect(t, strings.contains(fp, "dist="), fp)
	testing.expect(t, strings.contains(fp, "score="), fp)
	testing.expect(t, strings.contains(fp, `rel=same_row_as("silvia_camachoo")`), fp)

	// Also verify `cua_find` with `right_of` on AX node
	fp2, ferr2 := sg_test_call(
		&ctx,
		"cua_find",
		`{"surface":"mock:sg_all","role":"btn","right_of":"Invoice #402"}`,
	)
	testing.expect(t, !ferr2, fp2)
	testing.expect(t, strings.contains(fp2, `"Pay"`), fp2)
	testing.expect(t, strings.contains(fp2, "modality=ax"), fp2)
	testing.expect(t, strings.contains(fp2, "dist="), fp2)

	// 2. Skill compiler validates relational fields & interpolates `{handle}`, `{field}`, `{subject}`!
	bad_steps, _ := json.parse_string(`[{"op":"click","name":"Seguir","same_row_as":42}]`, allocator = context.temp_allocator)
	_, bad_err := skills_compile_draft(nil, bad_steps.(json.Array), nil, nil, context.temp_allocator)
	testing.expect(t, strings.contains(bad_err, "same_row_as"), bad_err)

	save_req := `{"action":"save","verify":"full","example_args":{"handle":"silvia_camachoo","field":"Subject","subject":"Quarterly update"},"skill":{` +
		`"name":"spatial_outreach",` +
		`"goal":"Follow creator row and fill subject below label",` +
		`"app":{"bundle_id":"com.apple.dt.Devices","name":"Device Hub"},` +
		`"params":[` +
			`{"name":"handle","type":"string","description":"Creator handle"},` +
			`{"name":"field","type":"string","description":"Field label"},` +
			`{"name":"subject","type":"string","description":"Subject text"}` +
		`],` +
		`"steps":[` +
			`{"op":"click","name":"Seguir|Follow","same_row_as":"{handle}"},` +
			`{"op":"fill","role":"input","below":"{field}","text":"{subject}"}` +
		`]` +
	`}}`
	sp, serr := sg_test_call(&ctx, "cua_skills", save_req)
	testing.expect(t, !serr, sp)
	testing.expect(t, strings.contains(sp, `"saved":true`), sp)
	testing.expect(t, strings.contains(sp, `"status":"verified"`), sp)

	// Verify ONLY silvia_camachoo's Seguir (native_id=4) was clicked and Subject field (native_id=6) was filled!
	m := registry_find_mock(&reg, "mock:sg_all")
	testing.expect(t, m != nil)
	for mn in m.nodes {
		switch mn.native_id {
		case 2: testing.expect_value(t, mn.value, "")
		case 4: testing.expect_value(t, mn.value, "clicked")
		case 6: testing.expect_value(t, mn.value, "Quarterly update")
		}
	}

	// 3. Scripted `cua_act` with spatial `read` + `optional` + relational `click`
	scr_p, scr_err := sg_test_call(
		&ctx,
		"cua_act",
		`{"surface":"mock:sg_all","actions":[{"op":"read","role":"btn","right_of":"Invoice #402","as":"pay_btn"},{"op":"click","name":"missing","optional":true},{"op":"click","role":"btn","right_of":"Invoice #402"}]}`,
	)
	testing.expect(t, !scr_err, scr_p)
	testing.expect(t, strings.contains(scr_p, `"ok":true`), scr_p)
	testing.expect(t, strings.contains(scr_p, "pay_btn"), scr_p)
	testing.expect(t, strings.contains(scr_p, "modality=ax"), scr_p)
	for mn in m.nodes {
		if mn.native_id == 8 {
			testing.expect_value(t, mn.value, "clicked")
		}
	}
}
