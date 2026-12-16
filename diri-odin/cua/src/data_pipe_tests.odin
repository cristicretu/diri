package cua

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
pipe_test_env_push :: proc(tag: string) -> (dir: string, prev_env: string, had_prev: bool) {
	prev, found := os.lookup_env(PIPE_ENV_DIR, context.allocator)
	dir = fmt.aprintf("%s/diri-cua-pipe-test-%s-%d", cua_tmp_dir(), tag, os.get_pid())
	skills_rm_rf(dir)
	pipe_reset_cache()
	_ = os.set_env(PIPE_ENV_DIR, dir)
	return dir, prev, found
}

@(private = "file")
pipe_test_env_pop :: proc(dir: string, prev_env: string, had_prev: bool) {
	pipe_reset_cache()
	if had_prev {
		_ = os.set_env(PIPE_ENV_DIR, prev_env)
	} else {
		_ = os.unset_env(PIPE_ENV_DIR)
	}
	delete(prev_env)
	skills_rm_rf(dir)
	delete(dir)
}

@(private = "file")
pipe_test_mcp_call :: proc(ctx: ^Mcp_Context, tool: string, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	obj := val.(json.Object)
	return mcp_dispatch_tool(ctx, tool, obj, context.temp_allocator)
}

@(test)
test_pipe_name_sanitization_and_permissions_and_reload :: proc(t: ^testing.T) {
	dir, prev, had_prev := pipe_test_env_push("perm")
	defer pipe_test_env_pop(dir, prev, had_prev)

	// Valid names (with and without @pipe: prefix)
	n1, ok1 := pipe_normalize_name("@pipe:creators")
	testing.expect(t, ok1 && n1 == "creators")
	n2, ok2 := pipe_normalize_name("stripe_invoices-2026")
	testing.expect(t, ok2 && n2 == "stripe_invoices-2026")

	// Path traversal and invalid name rejection
	bad_names := [?]string{
		"",
		"@pipe:",
		"../evil",
		"@pipe:../evil",
		"a/b",
		"a\\b",
		"..",
		".",
		"foo.bar",
		"has space",
		"pipe:double",
		strings.repeat("a", 65, context.temp_allocator),
	}
	for bn in bad_names {
		_, bok := pipe_normalize_name(bn)
		testing.expectf(t, !bok, "must reject unsafe pipe name %q", bn)
		_, _, aerr := pipe_append(bn, nil)
		testing.expectf(t, len(aerr) > 0, "pipe_append must reject %q", bn)
	}

	// Persistence round-trip across cache reset with special characters (quotes, newlines, tabs, unicode)
	r1 := make(Pipe_Row, 4, context.temp_allocator)
	r1["handle"] = "@silvia_c"
	r1["bio"] = "Hola! \"UGC\" creator\nLine 2\tMadrid ✨"
	r1["followers"] = "42500"
	r1["path"] = `C:\tmp\test`

	rows_in := [1]Pipe_Row{r1}
	added, total, aerr := pipe_append("@pipe:creators", rows_in[:], "handle")
	testing.expectf(t, len(aerr) == 0, "append err: %s", aerr)
	testing.expect_value(t, added, 1)
	testing.expect_value(t, total, 1)

	// Verify 0600 file permissions on Unix
	fpath := pipe_file_path("creators", context.temp_allocator)
	fi, serr := os.stat(fpath, context.temp_allocator)
	testing.expect(t, serr == nil, "persisted jsonl file must exist")
	when ODIN_OS != .Windows {
		expected_mode := os.Permissions{.Read_User, .Write_User}
		testing.expectf(t, fi.mode == expected_mode, "expected 0600 permissions, got %v", fi.mode)
	}

	// Drop in-memory cache and reload cleanly from disk
	pipe_reset_cache()
	qrows, matched, qerr := pipe_query("@pipe:creators", allocator = context.temp_allocator)
	testing.expectf(t, len(qerr) == 0, "query err: %s", qerr)
	testing.expect_value(t, matched, 1)
	testing.expect_value(t, len(qrows), 1)
	testing.expect_value(t, qrows[0]["handle"], "@silvia_c")
	testing.expect_value(t, qrows[0]["bio"], "Hola! \"UGC\" creator\nLine 2\tMadrid ✨")
	testing.expect_value(t, qrows[0]["followers"], "42500")
	testing.expect_value(t, qrows[0]["path"], `C:\tmp\test`)
}

@(test)
test_pipe_crud_dedupe_upsert_query_sort_and_transform :: proc(t: ^testing.T) {
	dir, prev, had_prev := pipe_test_env_push("crud")
	defer pipe_test_env_pop(dir, prev, had_prev)

	make_row :: proc(handle, name, bio, followers: string) -> Pipe_Row {
		r := make(Pipe_Row, 4, context.temp_allocator)
		r["handle"] = handle
		r["name"] = name
		r["bio"] = bio
		r["followers"] = followers
		return r
	}

	// 1. Append with dedupe_by
	batch1 := [3]Pipe_Row{
		make_row("ada", "Ada", "Odin & systems", "12000"),
		make_row("grace", "Grace", "Compilers and COBOL", "95000"),
		make_row("ada", "Ada Duplicate", "Should be skipped", "999"),
	}
	added, total, err := pipe_append("@pipe:devs", batch1[:], "handle")
	testing.expect(t, len(err) == 0)
	testing.expect_value(t, added, 2)
	testing.expect_value(t, total, 2)

	// Second append with overlap + new row
	batch2 := [2]Pipe_Row{
		make_row("grace", "Grace Dup", "Skipped", "1"),
		make_row("linus", "Linus", "Kernel & git", "250000"),
	}
	added2, total2, err2 := pipe_append("devs", batch2[:], "handle")
	testing.expect(t, len(err2) == 0)
	testing.expect_value(t, added2, 1)
	testing.expect_value(t, total2, 3)

	// 2. Upsert with merge_key (update existing + insert new)
	upd_row := make(Pipe_Row, 3, context.temp_allocator)
	upd_row["handle"] = "ada"
	upd_row["email"] = "ada@analytical.io"
	upd_row["followers"] = "18000"
	updated, total3, uerr := pipe_upsert("@pipe:devs", upd_row, "handle")
	testing.expect(t, len(uerr) == 0)
	testing.expect(t, updated)
	testing.expect_value(t, total3, 3)

	ins_row := make_row("margaret", "Margaret", "Apollo flight software", "64000")
	updated2, total4, uerr2 := pipe_upsert("@pipe:devs", ins_row, "handle")
	testing.expect(t, len(uerr2) == 0)
	testing.expect(t, !updated2)
	testing.expect_value(t, total4, 4)

	// Verify merge preserved earlier fields (`name`, `bio`) while updating `followers` & adding `email`
	ada_rows, ada_m, _ := pipe_query("@pipe:devs", filter_field = "handle", filter_contains = "ada", allocator = context.temp_allocator)
	testing.expect_value(t, ada_m, 1)
	testing.expect_value(t, ada_rows[0]["name"], "Ada")
	testing.expect_value(t, ada_rows[0]["bio"], "Odin & systems")
	testing.expect_value(t, ada_rows[0]["email"], "ada@analytical.io")
	testing.expect_value(t, ada_rows[0]["followers"], "18000")

	// 3. Query with filter_contains + filter_not_contains + numeric sort_by desc + pagination
	q1, m1, _ := pipe_query(
		"@pipe:devs",
		filter_field = "bio",
		filter_not_contains = "COBOL",
		sort_by = "followers",
		desc = true,
		offset = 0,
		limit = 2,
		allocator = context.temp_allocator,
	)
	testing.expect_value(t, m1, 3) // linus (250000), margaret (64000), ada (18000)
	testing.expect_value(t, len(q1), 2)
	testing.expect_value(t, q1[0]["handle"], "linus")
	testing.expect_value(t, q1[1]["handle"], "margaret")

	// 4. Template transform map
	fmap := make(map[string]string, 2, context.temp_allocator)
	fmap["message"] = "Hi {name}! Loved {bio} ({{verified}})"
	fmap["target"] = "{handle}"
	mapped := pipe_transform_map(ada_rows[0], fmap, context.temp_allocator)
	testing.expect_value(t, mapped["message"], "Hi Ada! Loved Odin & systems ({verified})")
	testing.expect_value(t, mapped["target"], "ada")
	testing.expect_value(t, mapped["email"], "ada@analytical.io")

	// 5. Compact summary + list + clear
	sum, serr := pipe_summary("@pipe:devs", 2, context.temp_allocator)
	testing.expect(t, len(serr) == 0)
	testing.expect(t, strings.contains(sum, `"pipe":"@pipe:devs"`), sum)
	testing.expect(t, strings.contains(sum, `"rows":4`), sum)
	sv, sjerr := json.parse(transmute([]u8)sum, allocator = context.temp_allocator)
	testing.expect(t, sjerr == .None, sum)
	so := sv.(json.Object)
	testing.expect_value(t, len(so["sample"].(json.Array)), 2)

	metas := pipe_list(context.temp_allocator)
	testing.expect_value(t, len(metas), 1)
	testing.expect_value(t, metas[0].name, "devs")
	testing.expect_value(t, metas[0].rows, 4)

	existed, cerr := pipe_clear("@pipe:devs")
	testing.expect(t, len(cerr) == 0 && existed)
	metas_after := pipe_list(context.temp_allocator)
	testing.expect_value(t, len(metas_after), 0)
}

@(test)
test_pipe_act_op_read_upsert_and_mcp_schema :: proc(t: ^testing.T) {
	dir, prev, had_prev := pipe_test_env_push("act_op")
	defer pipe_test_env_pop(dir, prev, had_prev)

	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	sroot := fmt.tprintf("%s/skills", dir)
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&eng, sroot)
	defer {
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}
	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &eng}
	defer delete(ctx.last_surface)

	// Verify MCP tools/list stays valid JSON and documents the pipe features.
	tools_json, has_tools := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has_tools)
	tv, terr := json.parse(transmute([]u8)tools_json, allocator = context.temp_allocator)
	testing.expect(t, terr == .None, "tools/list response must be valid JSON")
	testing.expect(t, tv != nil)
	testing.expect(t, strings.contains(tools_json, `"from_pipe"`))
	testing.expect(t, strings.contains(tools_json, `"into_pipe"`))
	testing.expect(t, strings.contains(tools_json, `"pipe_filter"`))
	testing.expect(t, strings.contains(tools_json, `"pipe_map"`))
	testing.expect(t, strings.contains(tools_json, `"pipe"`))

	// 1. `cua_act` pipe write (no surface required!)
	w_pay, w_err := pipe_test_mcp_call(&ctx, "cua_act", `{"actions":[{"op":"pipe","action":"write","pipe":"@pipe:creators","dedupe_by":"handle","rows":[{"handle":"silvia","name":"Silvia","niche":"Beauty"},{"handle":"mateo","name":"Mateo","niche":"Tech"},{"handle":"silvia","name":"Silvia Dup","niche":"Beauty"}]}]}`)
	testing.expect(t, !w_err, w_pay)
	testing.expect(t, strings.contains(w_pay, `"added":2`), w_pay)
	testing.expect(t, strings.contains(w_pay, `"rows":2`), w_pay)

	// 2. `cua_act` pipe filter + pipe_map into `@pipe:qualified`
	f_pay, f_err := pipe_test_mcp_call(&ctx, "cua_act", `{"actions":[{"op":"pipe","action":"filter","pipe":"@pipe:creators","into":"@pipe:qualified","filter_field":"niche","filter_contains":"Beauty","pipe_map":{"pitch":"Hi {name}! Love your {niche} videos"}}]}`)
	testing.expect(t, !f_err, f_pay)
	testing.expect(t, strings.contains(f_pay, `"matched":1`), f_pay)
	testing.expect(t, strings.contains(f_pay, `"@pipe:qualified"`), f_pay)

	// 3. `cua_act` pipe peek & list
	p_pay, p_err := pipe_test_mcp_call(&ctx, "cua_act", `{"actions":[{"op":"pipe","action":"peek","pipe":"@pipe:qualified","limit":5}]}`)
	testing.expect(t, !p_err, p_pay)
	testing.expect(t, strings.contains(p_pay, "Love your Beauty videos"), p_pay)

	l_pay, l_err := pipe_test_mcp_call(&ctx, "cua_act", `{"actions":[{"op":"pipe","action":"list"}]}`)
	testing.expect(t, !l_err, l_pay)
	testing.expect(t, strings.contains(l_pay, `"count":2`), l_pay)

	// 4. `cua_act` `read` with `into` + `merge_key` + `key_value` upserts straight into `@pipe:creators`
	prof_nodes := [2]Ui_Node{
		{role = .Static_Text, flags = {.Enabled}, bounds = {0.1, 0.1, 0.8, 0.1}, label = "Skincare & UGC in Madrid", native_id = 1},
		{role = .Static_Text, flags = {.Enabled}, bounds = {0.1, 0.25, 0.5, 0.1}, label = "48.2k followers", native_id = 2},
	}
	registry_add_mock(&reg, "mock:profile", .Mock_Surface, "Profile", "com.example.Social", prof_nodes[:])
	r_pay, r_err := pipe_test_mcp_call(&ctx, "cua_act", `{"surface":"mock:profile","actions":[{"op":"read","as":"bio","into":"@pipe:creators","merge_key":"handle","key_value":"silvia"}]}`)
	testing.expect(t, !r_err, r_pay)
	testing.expect(t, !strings.contains(r_pay, `"reads":`), "piped read must not dump raw reads payload")
	testing.expect(t, strings.contains(r_pay, `"@pipe:creators"`), r_pay)

	// Confirm the bio was merged onto silvia's existing row
	s_rows, s_m, _ := pipe_query("@pipe:creators", filter_field = "handle", filter_contains = "silvia", allocator = context.temp_allocator)
	testing.expect_value(t, s_m, 1)
	testing.expect_value(t, s_rows[0]["name"], "Silvia")
	testing.expect(t, strings.contains(s_rows[0]["bio"], "Skincare & UGC in Madrid"), s_rows[0]["bio"])

	// 5. `cua_act` pipe clear
	c_pay, c_err := pipe_test_mcp_call(&ctx, "cua_act", `{"actions":[{"op":"pipe","action":"clear","pipe":"@pipe:qualified"}]}`)
	testing.expect(t, !c_err, c_pay)
	testing.expect(t, strings.contains(c_pay, `"cleared":true`), c_pay)
}

@(test)
test_pipe_e2e_zero_token_pipeline_token_reduction :: proc(t: ^testing.T) {
	dir, prev, had_prev := pipe_test_env_push("e2e")
	defer pipe_test_env_pop(dir, prev, had_prev)

	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	sroot := fmt.tprintf("%s/skills", dir)
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&eng, sroot)
	defer {
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}

	// Build a 50-creator mock feed surface (realistic ~90-byte creator cards).
	CREATOR_COUNT :: 50
	feed_nodes := make([]Ui_Node, CREATOR_COUNT, context.temp_allocator)
	for i in 0 ..< CREATOR_COUNT {
		y := f32(0.02) + f32(i) * f32(0.019)
		feed_nodes[i] = Ui_Node{
			role      = .Static_Text,
			flags     = {.Enabled},
			bounds    = {0.05, y, 0.90, 0.015},
			label     = fmt.tprintf("@creator_%02d | Creator Name %02d | %dk followers | Skincare & daily UGC content studio", i + 1, i + 1, 20 + i * 3),
			native_id = u64(100 + i),
		}
	}
	registry_add_mock(&reg, "mock:tiktok_feed", .Mock_Surface, "TikTok Search", "com.example.TikTok", feed_nodes)

	// Build a mock CRM/Outreach surface where skills inspect bio & draft personalized DMs.
	app_nodes := [7]Ui_Node{
		{role = .Text_Field,  flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.10, 0.6, 0.08}, label = "Search Handle", native_id = 1},
		{role = .Static_Text, flags = {.Enabled},                        bounds = {0.1, 0.20, 0.8, 0.06}, label = "Verified UGC Creator | Skincare & Beauty Collabs | 4.8% avg engagement | 120+ brand partnerships | Madrid & Remote", native_id = 2},
		{role = .Static_Text, flags = {.Enabled},                        bounds = {0.1, 0.26, 0.8, 0.06}, label = "Recent hits: SPF routine (340k views), Glass skin serum review (195k views), Morning cleanser GRWM (280k views)", native_id = 6},
		{role = .Static_Text, flags = {.Enabled},                        bounds = {0.1, 0.32, 0.8, 0.06}, label = "Contact: collabs@creatorstudio.example | Rate card available | Ships EU & US | Bilingual EN/ES creator", native_id = 7},
		{role = .Text_Field,  flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.40, 0.6, 0.08}, label = "Recipient", native_id = 3},
		{role = .Text_Field,  flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.50, 0.6, 0.08}, label = "Message", native_id = 4},
		{role = .Button,      flags = {.Enabled, .Focusable},            bounds = {0.1, 0.62, 0.25, 0.08}, label = "Send Draft", native_id = 5},
	}
	registry_add_mock(&reg, "mock:outreach_app", .Mock_Surface, "Outreach App", "com.example.Outreach", app_nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &eng}
	defer delete(ctx.last_surface)

	// Save two skills: `enrich_creator` (collects bio) and `draft_outreach` (fills recipient + message).
	save_enrich := `{
		"action": "save",
		"app": "com.example.Outreach",
		"verify": "none",
		"skill": {
			"name": "enrich_creator",
			"goal": "Look up creator handle and collect bio text",
			"params": [{"name": "handle", "type": "string"}],
			"steps": [
				{"op": "fill", "role": "input", "name": "Search Handle", "text": "{handle}"},
				{"op": "collect", "as": "bio"}
			]
		}
	}`
	se_pay, se_err := pipe_test_mcp_call(&ctx, "cua_skills", save_enrich)
	testing.expect(t, !se_err, se_pay)

	save_dm := `{
		"action": "save",
		"app": "com.example.Outreach",
		"verify": "none",
		"skill": {
			"name": "draft_outreach",
			"goal": "Draft personalized creator outreach message",
			"params": [{"name": "recipient", "type": "string"}, {"name": "message", "type": "string"}],
			"steps": [
				{"op": "fill", "role": "input", "name": "Recipient", "text": "{recipient}"},
				{"op": "fill", "role": "input", "name": "Message", "text": "{message}"},
				{"op": "click", "role": "btn", "name": "Send Draft"}
			]
		}
	}`
	sd_pay, sd_err := pipe_test_mcp_call(&ctx, "cua_skills", save_dm)
	testing.expect(t, !sd_err, sd_pay)

	// ── Baseline (NO pipe): 3 stages dumping harvested rows, collected profiles, and inline args_list ──
	base_harvest_req := `{"surface":"mock:tiktok_feed","actions":[{"op":"harvest_list","max_pages":3}]}`
	base_harvest, bh_err := pipe_test_mcp_call(&ctx, "cua_act", base_harvest_req)
	testing.expect(t, !bh_err, base_harvest)

	args_sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&args_sb, `{"action":"run","app":"com.example.Outreach","skill":"enrich_creator","args_list":[`)
	for i in 0 ..< CREATOR_COUNT {
		if i > 0 do strings.write_byte(&args_sb, ',')
		fmt.sbprintf(&args_sb, `{{"handle":"@creator_%02d | Creator Name %02d | %dk followers | Skincare & daily UGC content studio"}}`, i + 1, i + 1, 20 + i * 3)
	}
	strings.write_string(&args_sb, `]}`)
	base_enrich_req := strings.to_string(args_sb)
	base_enrich_resp, be_err := pipe_test_mcp_call(&ctx, "cua_skills", base_enrich_req)
	testing.expect(t, !be_err, base_enrich_resp)

	dm_sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&dm_sb, `{"action":"run","app":"com.example.Outreach","skill":"draft_outreach","args_list":[`)
	for i in 0 ..< CREATOR_COUNT {
		if i > 0 do strings.write_byte(&dm_sb, ',')
		fmt.sbprintf(&dm_sb, `{{"recipient":"@creator_%02d","message":"Hi @creator_%02d! Loved your bio: Verified UGC Creator | Skincare & Beauty Collabs"}}`, i + 1, i + 1)
	}
	strings.write_string(&dm_sb, `]}`)
	base_dm_req := strings.to_string(dm_sb)
	base_dm_resp, bd_err := pipe_test_mcp_call(&ctx, "cua_skills", base_dm_req)
	testing.expect(t, !bd_err, base_dm_resp)

	baseline_resp_bytes := len(base_harvest) + len(base_enrich_resp) + len(base_dm_resp)
	baseline_wire_bytes := len(base_harvest_req) + len(base_enrich_req) + len(base_dm_req) + baseline_resp_bytes

	// ── Zero-Token Pipe Pipeline: Stage 1 -> Stage 2 -> Stage 3 ──
	// Stage 1: harvest_list directly into @pipe:creators
	s1_req := `{"surface":"mock:tiktok_feed","actions":[{"op":"harvest_list","max_pages":3,"into":"@pipe:creators","dedupe_by":"text"}]}`
	s1_pay, s1_err := pipe_test_mcp_call(&ctx, "cua_act", s1_req)
	testing.expect(t, !s1_err, s1_pay)
	testing.expect(t, strings.contains(s1_pay, `"pipe":{"pipe":"@pipe:creators","rows":50`), s1_pay)
	testing.expect(t, !strings.contains(s1_pay, `"harvested":[`), "piped harvest_list must not dump harvested rows")

	// Stage 2: cua_skills(run, from_pipe: "@pipe:creators", into_pipe: "@pipe:enriched")
	s2_req := `{
		"action": "run",
		"app": "com.example.Outreach",
		"skill": "enrich_creator",
		"from_pipe": "@pipe:creators",
		"into_pipe": "@pipe:enriched",
		"pipe_map": {"handle": "{text}"}
	}`
	s2_pay, s2_err := pipe_test_mcp_call(&ctx, "cua_skills", s2_req)
	testing.expect(t, !s2_err, s2_pay)
	testing.expect(t, strings.contains(s2_pay, `"succeeded":50`), s2_pay)
	testing.expect(t, strings.contains(s2_pay, `"@pipe:enriched"`), s2_pay)
	testing.expect(t, strings.contains(s2_pay, `"rows":50`), s2_pay)

	// Stage 3: cua_skills(run, from_pipe: "@pipe:enriched", pipe_filter, pipe_map)
	s3_req := `{
		"action": "run",
		"app": "com.example.Outreach",
		"skill": "draft_outreach",
		"from_pipe": "@pipe:enriched",
		"pipe_filter": {"field": "bio", "contains": "Skincare"},
		"pipe_map": {"recipient": "{handle}", "message": "Hi {handle}! Loved your bio: {bio}"}
	}`
	s3_pay, s3_err := pipe_test_mcp_call(&ctx, "cua_skills", s3_req)
	testing.expect(t, !s3_err, s3_pay)
	testing.expect(t, strings.contains(s3_pay, `"succeeded":50`), s3_pay)
	testing.expect(t, strings.contains(s3_pay, `"total_matched":50`), s3_pay)

	// Verify the final templated message actually reached the mock UI input!
	outreach_mock := registry_find_mock(&reg, "mock:outreach_app")
	testing.expect(t, outreach_mock != nil)
	testing.expect(t, strings.contains(outreach_mock.nodes[4].value, "@creator_50"), outreach_mock.nodes[4].value)
	testing.expect(t, strings.contains(outreach_mock.nodes[5].value, "Hi @creator_50"), outreach_mock.nodes[5].value)
	testing.expect(t, strings.contains(outreach_mock.nodes[5].value, "Verified UGC Creator"), outreach_mock.nodes[5].value)

	// Verify pagination (`pipe_offset` + `pipe_limit` + `next_offset`)
	pg1, pg1_err := pipe_test_mcp_call(&ctx, "cua_skills", `{
		"action": "run",
		"app": "com.example.Outreach",
		"skill": "draft_outreach",
		"from_pipe": "@pipe:enriched",
		"pipe_offset": 0,
		"pipe_limit": 20,
		"pipe_map": {"recipient": "{handle}", "message": "Page 1: {handle}"}
	}`)
	testing.expect(t, !pg1_err, pg1)
	testing.expect(t, strings.contains(pg1, `"ran":20`), pg1)
	testing.expect(t, strings.contains(pg1, `"next_offset":20`), pg1)

	pg3, pg3_err := pipe_test_mcp_call(&ctx, "cua_skills", `{
		"action": "run",
		"app": "com.example.Outreach",
		"skill": "draft_outreach",
		"from_pipe": "@pipe:enriched",
		"pipe_offset": 40,
		"pipe_limit": 20,
		"pipe_map": {"recipient": "{handle}", "message": "Page 3: {handle}"}
	}`)
	testing.expect(t, !pg3_err, pg3)
	testing.expect(t, strings.contains(pg3, `"ran":10`), pg3)
	testing.expect(t, !strings.contains(pg3, `"next_offset":`), pg3)

	// Verify >95% token/payload reduction in returned MCP payloads (and total wire traffic)!
	pipe_resp_bytes := len(s1_pay) + len(s2_pay) + len(s3_pay)
	pipe_wire_bytes := len(s1_req) + len(s2_req) + len(s3_req) + pipe_resp_bytes
	resp_reduction_pct := (1.0 - f64(pipe_resp_bytes) / f64(baseline_resp_bytes)) * 100.0
	wire_reduction_pct := (1.0 - f64(pipe_wire_bytes) / f64(baseline_wire_bytes)) * 100.0
	log.infof("[data_pipe e2e] resp: baseline=%d bytes -> pipe=%d bytes (s1=%d, s2=%d, s3=%d), reduction=%.2f%% | total_wire: baseline=%d -> pipe=%d, reduction=%.2f%%",
		baseline_resp_bytes, pipe_resp_bytes, len(s1_pay), len(s2_pay), len(s3_pay), resp_reduction_pct,
		baseline_wire_bytes, pipe_wire_bytes, wire_reduction_pct)
	testing.expectf(t, resp_reduction_pct > 95.0,
		"expected >95%% MCP response payload reduction, got %.2f%% (baseline=%d, pipe=%d)",
		resp_reduction_pct, baseline_resp_bytes, pipe_resp_bytes)
	testing.expectf(t, wire_reduction_pct > 95.0,
		"expected >95%% total wire payload reduction, got %.2f%% (baseline=%d, pipe=%d)",
		wire_reduction_pct, baseline_wire_bytes, pipe_wire_bytes)
}

@(test)
test_pipe_benchmark_10000_rows :: proc(t: ^testing.T) {
	dir, prev, had_prev := pipe_test_env_push("bench10k")
	defer pipe_test_env_pop(dir, prev, had_prev)

	N :: 10_000
	rows := make([]Pipe_Row, N, context.temp_allocator)
	for i in 0 ..< N {
		r := make(Pipe_Row, 4, context.temp_allocator)
		r["id"] = fmt.tprintf("inv_%05d", i)
		r["handle"] = fmt.tprintf("@creator_%05d", i)
		r["tier"] = (i % 4 == 0) ? "pro_verified" : "standard"
		r["bio"] = (i % 10 == 0) ? "Skincare UGC creator" : "General lifestyle creator"
		rows[i] = r
	}

	// Benchmark: write 10,000 rows (with dedupe + atomic 0600 JSONL persist) -> filter -> stream into consumer
	t0 := time.tick_now()
	added, total, aerr := pipe_append("@pipe:bench_10k", rows, "id")
	t_write := time.duration_milliseconds(time.tick_since(t0))

	t1 := time.tick_now()
	filtered, matched, qerr := pipe_query(
		"@pipe:bench_10k",
		filter_field = "tier",
		filter_contains = "pro_verified",
		filter_not_contains = "blocked",
		allocator = context.temp_allocator,
	)
	fmap := make(map[string]string, 1, context.temp_allocator)
	fmap["msg"] = "Hi {handle}: {bio}"
	consumed := 0
	for r in filtered {
		m := pipe_transform_map(r, fmap, context.temp_allocator)
		if len(m["msg"]) > 0 do consumed += 1
	}
	t_stream := time.duration_milliseconds(time.tick_since(t1))
	t_total := time.duration_milliseconds(time.tick_since(t0))

	// Also measure cold reload from disk (informational).
	pipe_reset_cache()
	t2 := time.tick_now()
	_, reload_matched, rerr := pipe_query("@pipe:bench_10k", limit = 5, allocator = context.temp_allocator)
	t_reload := time.duration_milliseconds(time.tick_since(t2))

	testing.expectf(t, len(aerr) == 0 && len(qerr) == 0 && len(rerr) == 0, "bench errors: %s / %s / %s", aerr, qerr, rerr)
	testing.expect_value(t, added, N)
	testing.expect_value(t, total, N)
	testing.expect_value(t, matched, N / 4)
	testing.expect_value(t, consumed, N / 4)
	testing.expect_value(t, reload_matched, N)

	log.infof("[data_pipe 10k bench] write+dedupe+0600_jsonl=%.2fms | filter+map+stream=%.2fms | total=%.2fms | cold_reload=%.2fms",
		t_write, t_stream, t_total, t_reload)
	testing.expectf(t, t_total < 50.0, "expected 10,000-row write+filter+stream < 50ms, got %.2fms (write=%.2fms, stream=%.2fms)",
		t_total, t_write, t_stream)
}

@(test)
test_pipe_summary_utf8_rune_safe_truncation :: proc(t: ^testing.T) {
	dir, prev, had_prev := pipe_test_env_push("utf8_trunc")
	defer pipe_test_env_pop(dir, prev, had_prev)

	// Craft cell values whose multi-byte UTF-8 runes deliberately straddle byte 48 (PIPE_SAMPLE_CELL_CAP):
	//   - 2-byte Spanish accent 'ó' (0xC3 0xB3) at bytes 47..48
	//   - 2-byte inverted question '¿' (0xC2 0xBF) at bytes 47..48
	//   - 3-byte em-dash '—' (0xE2 0x80 0x94) at bytes 46..48 and 47..49
	//   - 2-byte Arabic text spanning past byte 48
	//   - 4-byte emoji '🚀' (0xF0 0x9F 0x9A 0x80) at bytes 45..48, 46..49, and 47..50
	pad47 := strings.repeat("a", 47, context.temp_allocator)
	pad46 := strings.repeat("b", 46, context.temp_allocator)
	pad45 := strings.repeat("c", 45, context.temp_allocator)

	cases := [?]string{
		fmt.tprintf("%só_spanish_suffix", pad47),
		fmt.tprintf("%s¿como_estas_hoy?", pad47),
		fmt.tprintf("%s—emdash_at_46", pad46),
		fmt.tprintf("%s—emdash_at_47", pad47),
		"مرحبا بكم في عالم صناعة المحتوى والجمال والتقنية والعناية بالبشرة",
		fmt.tprintf("%s🚀emoji_45", pad45),
		fmt.tprintf("%s🚀emoji_46", pad46),
		fmt.tprintf("%s🚀emoji_47", pad47),
	}

	rows := make([]Pipe_Row, len(cases), context.temp_allocator)
	for val, i in cases {
		testing.expectf(t, len(val) > PIPE_SAMPLE_CELL_CAP, "case %d must exceed PIPE_SAMPLE_CELL_CAP", i)
		r := make(Pipe_Row, 2, context.temp_allocator)
		r["id"] = fmt.tprintf("row_%d", i)
		r["bio"] = val
		rows[i] = r
	}

	added, total, aerr := pipe_append("@pipe:utf8_samples", rows, "id")
	testing.expectf(t, len(aerr) == 0, "pipe_append err: %s", aerr)
	testing.expect_value(t, added, len(cases))
	testing.expect_value(t, total, len(cases))

	summary, serr := pipe_summary("@pipe:utf8_samples", len(cases), context.temp_allocator)
	testing.expectf(t, len(serr) == 0, "pipe_summary err: %s", serr)
	testing.expect(t, utf8.valid_string(summary), "pipe_summary JSON must be valid UTF-8")

	parsed, perr := json.parse_string(summary, allocator = context.temp_allocator)
	testing.expectf(t, perr == .None, "pipe_summary must parse as valid JSON, got %v: %s", perr, summary)
	obj := parsed.(json.Object)
	samples := obj["sample"].(json.Array)
	testing.expect_value(t, len(samples), len(cases))
	for sv, i in samples {
		sobj := sv.(json.Object)
		bio := string(sobj["bio"].(json.String))
		testing.expectf(t, utf8.valid_string(bio), "sample %d bio must be valid UTF-8", i)
		testing.expectf(t, strings.has_suffix(bio, "..."), "sample %d bio should end with ellipsis, got %q", i, bio)
		testing.expectf(t, len(bio) <= PIPE_SAMPLE_CELL_CAP + 3, "sample %d bio exceeded cap+3: %d", i, len(bio))
	}
}
