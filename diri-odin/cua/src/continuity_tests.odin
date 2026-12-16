package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
continuity_test_env_push :: proc(tag: string) -> (dir: string, prev_env: string, had_prev: bool) {
	prev, found := os.lookup_env(PIPE_ENV_DIR, context.allocator)
	dir = fmt.aprintf("%s/diri-cua-continuity-test-%s-%d", cua_tmp_dir(), tag, os.get_pid())
	skills_rm_rf(dir)
	pipe_reset_cache()
	_ = os.set_env(PIPE_ENV_DIR, dir)
	return dir, prev, found
}

@(private = "file")
continuity_test_env_pop :: proc(dir: string, prev_env: string, had_prev: bool) {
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
continuity_test_mcp_call :: proc(ctx: ^Mcp_Context, tool: string, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad test json", true
	obj := val.(json.Object)
	return mcp_dispatch_tool(ctx, tool, obj, context.temp_allocator)
}

@(test)
test_continuity_surface_aliases :: proc(t: ^testing.T) {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer {
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}

	// Empty registry -> clean errors for every logical alias; explicit IDs pass straight through.
	_, ok_empty_p, err_empty_p := continuity_resolve_surface(&reg, &sm, "phone")
	testing.expect(t, !ok_empty_p && strings.contains(err_empty_p, "no active phone surface"), err_empty_p)

	_, ok_empty_m, err_empty_m := continuity_resolve_surface(&reg, &sm, "mac:Numbers")
	testing.expect(t, !ok_empty_m && strings.contains(err_empty_m, "no open Mac window"), err_empty_m)

	_, ok_empty_w, err_empty_w := continuity_resolve_surface(&reg, &sm, "web:github.com")
	testing.expect(t, !ok_empty_w && strings.contains(err_empty_w, "no open browser tab"), err_empty_w)

	for explicit in ([?]string{"mirror:901", "win:401", "tab:B12", "sim:UDID-1", "mock:iphone"}) {
		sid, ok_ex, err_ex := continuity_resolve_surface(&reg, &sm, explicit)
		testing.expectf(t, ok_ex && len(err_ex) == 0 && sid == explicit, "explicit %q -> got %q (err=%q)", explicit, sid, err_ex)
	}

	// Simulator fallback when no physical mirror is present.
	registry_add_mock(&reg, "sim:SIM-16", .Ios_Simulator, "iPhone 16 Simulator", "iOS 18.4", nil)
	sid_sim, ok_sim, err_sim := continuity_resolve_surface(&reg, &sm, "phone")
	testing.expectf(t, ok_sim && len(err_sim) == 0 && sid_sim == "sim:SIM-16", "expected simulator fallback, got %q (%q)", sid_sim, err_sim)

	// Add physical mirror windows: generic Device Hub + titled iPhone 16 Pro -> must prefer iPhone-titled mirror over sim!
	registry_add_mock(&reg, "mirror:800", .Iphone_Mirror, "Device Hub", "iPhone Mirroring", nil)
	registry_add_mock(&reg, "mirror:801", .Iphone_Mirror, "Cristian's iPhone 16 Pro", "iPhone Mirroring", nil)
	sid_ph, ok_ph, _ := continuity_resolve_surface(&reg, &sm, "phone")
	testing.expect_value(t, ok_ph, true)
	testing.expect_value(t, sid_ph, "mirror:801")

	sid_iph, ok_iph, _ := continuity_resolve_surface(&reg, &sm, "iphone")
	testing.expect(t, ok_iph && sid_iph == "mirror:801", sid_iph)

	// Desktop Mac windows & browser tabs.
	registry_add_mock(&reg, "win:401", .Desktop_Window, "Q4 Budget.numbers", "Numbers", nil)
	registry_add_mock(&reg, "win:402", .Desktop_Window, "Inbox — Mail", "com.apple.mail", nil)
	registry_add_mock(&reg, "tab:T1", .Browser_Tab, "Issues · Linear", "https://linear.app/diri/team/ENG", nil)
	registry_add_mock(&reg, "tab:T2", .Browser_Tab, "cristicretu/diri", "https://github.com/cristicretu/diri", nil)

	sid_num, ok_num, _ := continuity_resolve_surface(&reg, &sm, "mac:Numbers")
	testing.expect(t, ok_num && sid_num == "win:401", sid_num)

	sid_mail, ok_mail, _ := continuity_resolve_surface(&reg, &sm, "mac:Mail")
	testing.expect(t, ok_mail && sid_mail == "win:402", sid_mail)

	sid_gh, ok_gh, _ := continuity_resolve_surface(&reg, &sm, "web:github.com")
	testing.expect(t, ok_gh && sid_gh == "tab:T2", sid_gh)

	sid_lin, ok_lin, _ := continuity_resolve_surface(&reg, &sm, "web:Linear")
	testing.expect(t, ok_lin && sid_lin == "tab:T1", sid_lin)

	_, ok_miss, _ := continuity_resolve_surface(&reg, &sm, "mac:Photoshop")
	testing.expect(t, !ok_miss, "missing mac app must return error")
}

@(test)
test_continuity_extractors :: proc(t: ^testing.T) {
	// 1. OTP / 2FA: ignores clock 13:34, battery 100%, date 2026-12-16, price $1,250.00
	sms_ocr := "13:34 5G 100%\nFrom: 729725\n2026-12-16\nTotal: $1,250.00\nYour Stripe verification code is 482913. Expires in 10 min."
	otp1, ok1 := continuity_extract("otp", sms_ocr)
	testing.expect(t, ok1)
	testing.expect_value(t, otp1.primary, "482913")

	// Grouped 3+3 Authenticator code on next line after keyword
	auth_ocr := "09:41 LTE 98%\nGoogle Authenticator\nVerification code\n739 104\n"
	otp2, ok2 := continuity_extract("2fa", auth_ocr)
	testing.expect(t, ok2)
	testing.expect_value(t, otp2.primary, "739104")

	// Multilingual OTP: Spanish "código" and Romanian "cod"
	es_otp, ok_es := continuity_extract("otp", "13:34 100\nTu código de verificación es 619042.")
	testing.expect(t, ok_es)
	testing.expect_value(t, es_otp.primary, "619042")

	ro_otp, ok_ro := continuity_extract("otp", "13:34\nCod de confirmare: 8421")
	testing.expect(t, ok_ro)
	testing.expect_value(t, ro_otp.primary, "8421")

	// Noise-only status bar must NOT false-match clock or battery as OTP
	_, ok_noise := continuity_extract("otp", "13:34  5G  100%\nBattery 100\n2026-12-16\n$1,250.00")
	testing.expect(t, !ok_noise, "status bar clock/battery/date/price must not match as OTP")

	// 2. URL extractor: full URLs, bare domain links, @handles (ignoring email domains & @refs)
	bio_text := "@1 btn \"Back\"\nContact: creator@agency.com\nPortfolio: https://studio.example.com/reel?id=7.\nAlso check linktr.ee/silvia_ugc and instagram.com/silvia\nFollow @silvia_ugc"
	ures, uok := continuity_extract("url", bio_text)
	testing.expect(t, uok)
	testing.expect_value(t, ures.primary, "https://studio.example.com/reel?id=7")
	found_linktr := false
	found_ig := false
	found_handle := false
	for m in ures.matches {
		if m == "linktr.ee/silvia_ugc" do found_linktr = true
		if m == "instagram.com/silvia" do found_ig = true
		if m == "@silvia_ugc" do found_handle = true
		testing.expectf(t, m != "agency.com" && m != "@1", "must not extract email domain or @ref: %q", m)
	}
	testing.expect(t, found_linktr && found_ig && found_handle, "expected linktr.ee, instagram.com, and @handle")

	// 3. Email extractor
	eres, eok := continuity_extract("email", "Reach out to Creator@Agency.com or collabs+vip@brand.co.uk (duplicate: creator@agency.com).")
	testing.expect(t, eok)
	testing.expect_value(t, eres.primary, "Creator@Agency.com")
	testing.expect_value(t, len(eres.matches), 2)
	testing.expect_value(t, eres.matches[1], "collabs+vip@brand.co.uk")

	// 4. Phone number extractor (international + local, ignoring dates/timestamps)
	pres, pok := continuity_extract("phone_number", "13:34 on 2026-12-16\nCall +40 721 555 890 or +1 (415) 555-0192")
	testing.expect(t, pok)
	testing.expect_value(t, pres.primary, "+40 721 555 890")
	testing.expect_value(t, len(pres.matches), 2)

	// 5. Invoice / KV extractor ($1,250.00, 4.8M SAR, €420 + labels)
	inv_text := "Invoice #INV-2026-042\nVendor: Acme Creative LLC\nSubtotal: $1,100.00\nTax: $150.00\nTotal: $1,250.00\nValuation: 4.8M SAR\nBonus: €420"
	ires, iok := continuity_extract("invoice", inv_text)
	testing.expect(t, iok)
	testing.expect_value(t, ires.primary, "$1,250.00")
	testing.expect_value(t, ires.kv["invoice_number"], "INV-2026-042")
	testing.expect_value(t, ires.kv["vendor"], "Acme Creative LLC")
	testing.expect_value(t, ires.kv["total"], "$1,250.00")
	testing.expect_value(t, ires.kv["valuation"], "4.8M SAR")
	testing.expect_value(t, ires.kv["bonus"], "€420")
	testing.expect(t, len(ires.matches) >= 5, "expected all 5 currency values")

	// 6. Rows extractor + TSV / Markdown / JSON formatting
	rows_text := "@silvia | Beauty UGC | silvia@agency.com | $1,250.00\n@mateo | Tech Reviews | mateo@studio.io | €420"
	rres, rok := continuity_extract("rows", rows_text)
	testing.expect(t, rok)
	testing.expect_value(t, len(rres.rows), 2)
	testing.expect_value(t, rres.rows[0]["handle"], "@silvia")
	testing.expect_value(t, rres.rows[0]["email"], "silvia@agency.com")
	testing.expect_value(t, rres.rows[0]["amount"], "$1,250.00")
	testing.expect_value(t, rres.rows[1]["handle"], "@mateo")

	tsv := continuity_format_rows(rres.rows, "tsv")
	testing.expect(t, strings.contains(tsv, "\t") && strings.contains(tsv, "@silvia") && strings.contains(tsv, "mateo@studio.io"), tsv)

	md := continuity_format_rows(rres.rows, "markdown")
	testing.expect(t, strings.contains(md, "| --- |") && strings.contains(md, "@silvia"), md)

	js := continuity_format_rows(rres.rows, "json")
	jv, jerr := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	testing.expect(t, jerr == .None && len(jv.(json.Array)) == 2, js)
}

@(test)
test_continuity_phone_to_mac_otp_handoff :: proc(t: ^testing.T) {
	dir, prev, had_prev := continuity_test_env_push("otp_handoff")
	defer continuity_test_env_pop(dir, prev, had_prev)

	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&eng, fmt.tprintf("%s/skills", dir))
	defer {
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}

	// Mock iPhone Messages screen (with status bar clock/battery noise + Stripe 2FA SMS)
	iphone_nodes := [5]Ui_Node{
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.06, 0.02, 0.15, 0.03}, label = "13:34", native_id = 1},
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.82, 0.02, 0.12, 0.03}, label = "100%", native_id = 2},
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.16, 0.60, 0.05}, label = "Stripe", native_id = 3},
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.24, 0.80, 0.08}, label = "Your Stripe verification code is 482913. Do not share it.", native_id = 4},
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.36, 0.40, 0.04}, label = "2026-12-16", native_id = 5},
	}
	registry_add_mock(&reg, "mock:iphone", .Mock_Surface, "iPhone 16 Pro", "iPhone Mirroring", iphone_nodes[:])

	// Mock Mac Browser tab (`https://dashboard.stripe.com/login`) with Verification code input
	web_nodes := [4]Ui_Node{
		{role = .Static_Text, flags = {.Enabled},                        bounds = {0.20, 0.18, 0.40, 0.05}, label = "Verification code", native_id = 10},
		{role = .Text_Field,  flags = {.Enabled, .Editable, .Focusable}, bounds = {0.20, 0.25, 0.40, 0.07}, label = "Verification code", native_id = 11},
		{role = .Text_Field,  flags = {.Enabled, .Editable, .Focusable}, bounds = {0.20, 0.42, 0.40, 0.07}, label = "Backup field",      native_id = 12},
		{role = .Button,      flags = {.Enabled, .Focusable},            bounds = {0.20, 0.56, 0.20, 0.07}, label = "Verify",            native_id = 13},
	}
	registry_add_mock(&reg, "mock:mac_web", .Mock_Surface, "Stripe Sign In", "https://dashboard.stripe.com/login", web_nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &eng}
	defer delete(ctx.last_surface)

	// Verify MCP tools/list stays valid JSON and advertises handoff/continuity schema.
	tools_json, has_tools := mcp_handle_line(&ctx, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`, context.temp_allocator)
	testing.expect(t, has_tools)
	_, tjerr := json.parse(transmute([]u8)tools_json, allocator = context.temp_allocator)
	testing.expect(t, tjerr == .None, "tools/list must be valid JSON")
	testing.expect(t, strings.contains(tools_json, `"handoff"`))
	testing.expect(t, strings.contains(tools_json, `"from_surface"`))
	testing.expect(t, strings.contains(tools_json, `"to_surface"`))

	// 1. Single-call Phone -> Mac Web 2FA OTP handoff (using logical aliases `"phone"` -> `"web:stripe.com"`!)
	pay, is_err := continuity_test_mcp_call(&ctx, "cua_act", `{
		"actions": [{
			"op": "handoff",
			"from_surface": "phone",
			"extract": "otp",
			"to_surface": "web:stripe.com",
			"to_role": "input",
			"to_name": "Verification code",
			"submit": false
		}]
	}`)
	testing.expectf(t, !is_err, "handoff failed: %s", pay)
	testing.expect(t, strings.contains(pay, `"extracted":"482913"`), pay)
	testing.expect(t, strings.contains(pay, `"delivered":true`), pay)
	testing.expect(t, strings.contains(pay, `"from_surface":"mock:iphone"`), pay)
	testing.expect(t, strings.contains(pay, `"to_surface":"mock:mac_web"`), pay)

	// Verify exact code landed in Mac input node (native_id == 11) and ctx.last_surface switched to mock:mac_web.
	mac_m := registry_find_mock(&reg, "mock:mac_web")
	testing.expect(t, mac_m != nil)
	testing.expect_value(t, mac_m.nodes[1].value, "482913")
	testing.expect_value(t, ctx.last_surface, "mock:mac_web")

	// 2. Also verify Unified Scene Graph spatial destination anchor (`to_below: "Verification code"`)
	//    on a second input without relying on `to_name`!
	delete(mac_m.nodes[1].value)
	mac_m.nodes[1].value = strings.clone("")
	pay2, is_err2 := continuity_test_mcp_call(&ctx, "cua_act", `{
		"actions": [{
			"op": "continuity",
			"from_surface": "phone",
			"extract": "otp",
			"into": "@pipe:auth_codes",
			"to_surface": "web:stripe.com",
			"to_role": "input",
			"to_below": "Verification code"
		}]
	}`)
	testing.expectf(t, !is_err2, "spatial continuity handoff failed: %s", pay2)
	testing.expect_value(t, mac_m.nodes[1].value, "482913")
	testing.expect(t, strings.contains(pay2, `"@pipe:auth_codes"`), pay2)

	// Confirm the OTP was persisted into @pipe:auth_codes too.
	crows, cm, cerr := pipe_query("@pipe:auth_codes", allocator = context.temp_allocator)
	testing.expect(t, len(cerr) == 0 && cm == 1 && crows[0]["otp"] == "482913")
}

@(test)
test_continuity_bulk_pipe_handoff_and_reverse :: proc(t: ^testing.T) {
	dir, prev, had_prev := continuity_test_env_push("bulk_handoff")
	defer continuity_test_env_pop(dir, prev, had_prev)

	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&eng, fmt.tprintf("%s/skills", dir))
	defer {
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}

	// 25 creator leads on iPhone
	LEAD_COUNT :: 25
	lead_nodes := make([]Ui_Node, LEAD_COUNT + 1, context.temp_allocator)
	for i in 0 ..< LEAD_COUNT {
		y := f32(0.05) + f32(i) * f32(0.032)
		lead_nodes[i] = Ui_Node{
			role      = .Static_Text,
			flags     = {.Enabled, .Ocr_Derived},
			bounds    = {0.05, y, 0.90, 0.024},
			label     = fmt.tprintf("@lead_%02d | Creator %02d | lead_%02d@agency.com | $%d00", i + 1, i + 1, i + 1, 10 + i),
			native_id = u64(100 + i),
		}
	}
	// DM input field on iPhone for reverse handoff test
	lead_nodes[LEAD_COUNT] = Ui_Node{
		role      = .Text_Field,
		flags     = {.Enabled, .Editable, .Focusable},
		bounds    = {0.08, 0.90, 0.84, 0.06},
		label     = "DM Draft",
		native_id = 999,
	}
	registry_add_mock(&reg, "mock:iphone", .Mock_Surface, "iPhone 16 Pro", "iPhone Mirroring", lead_nodes)

	// Open Mac Numbers table surface
	num_nodes := [2]Ui_Node{
		{role = .Static_Text, flags = {.Enabled},                        bounds = {0.05, 0.05, 0.50, 0.05}, label = "Creator Leads Sheet", native_id = 1},
		{role = .Text_Field,  flags = {.Enabled, .Editable, .Focusable}, bounds = {0.05, 0.14, 0.90, 0.70}, label = "Sheet Table",         native_id = 2},
	}
	registry_add_mock(&reg, "mock:mac_numbers", .Mock_Surface, "Leads.numbers", "Numbers", num_nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &eng}
	defer delete(ctx.last_surface)

	// 1. Phone -> @pipe:leads -> Mac Numbers TSV in ONE call with ZERO bulk tokens in the LLM response!
	pay, is_err := continuity_test_mcp_call(&ctx, "cua_act", `{
		"actions": [{
			"op": "handoff",
			"from_surface": "phone",
			"harvest_pages": 3,
			"into": "@pipe:leads",
			"dedupe_by": "text",
			"to_surface": "mac:Numbers",
			"format": "tsv"
		}]
	}`)
	testing.expectf(t, !is_err, "bulk handoff failed: %s", pay)
	testing.expect(t, strings.contains(pay, `"delivered":true`), pay)
	testing.expect(t, strings.contains(pay, `"format":"tsv"`), pay)
	testing.expect(t, strings.contains(pay, `"@pipe:leads"`), pay)

	// Verify zero-token guarantee: bulk rows did NOT flood the LLM tool response!
	testing.expectf(t, len(pay) < 1200, "bulk handoff receipt must stay tiny (<1200 bytes), got %d bytes: %s", len(pay), pay)
	testing.expect(t, !strings.contains(pay, "lead_25@agency.com"), "25th row must not be dumped to LLM")

	// Verify @pipe:leads holds all 25 rows with auto-extracted handle/email/amount!
	prows, pm, perr := pipe_query("@pipe:leads", allocator = context.temp_allocator)
	testing.expectf(t, len(perr) == 0 && pm >= LEAD_COUNT, "expected >=%d pipe rows, got %d (err=%q)", LEAD_COUNT, pm, perr)
	testing.expect(t, len(prows) >= LEAD_COUNT)

	// Verify Mac Numbers received valid multi-line TSV containing all 25 rows!
	num_m := registry_find_mock(&reg, "mock:mac_numbers")
	testing.expect(t, num_m != nil)
	tsv_landed := num_m.nodes[1].value
	testing.expect(t, strings.contains(tsv_landed, "\t"), "expected TSV tabs in Numbers cell")
	testing.expect(t, strings.contains(tsv_landed, "@lead_01"), "expected first lead in Numbers TSV")
	testing.expect(t, strings.contains(tsv_landed, "lead_25@agency.com"), "expected 25th lead in Numbers TSV")

	// 2. Reverse handoff: Mac `@pipe:leads` (filtered) -> iPhone DM composer!
	rev_pay, rev_err := continuity_test_mcp_call(&ctx, "cua_act", `{
		"actions": [{
			"op": "handoff",
			"from_pipe": "@pipe:leads",
			"filter_field": "handle",
			"filter_contains": "@lead_07",
			"template": "Hi {handle}, loved your work! Sending details to {email}.",
			"to_surface": "phone",
			"to_role": "input",
			"to_name": "DM Draft"
		}]
	}`)
	testing.expectf(t, !rev_err, "reverse pipe->phone handoff failed: %s", rev_pay)
	phone_m := registry_find_mock(&reg, "mock:iphone")
	testing.expect_value(t, phone_m.nodes[LEAD_COUNT].value, "Hi @lead_07, loved your work! Sending details to lead_07@agency.com.")
}

@(test)
test_continuity_cross_surface_skills :: proc(t: ^testing.T) {
	dir, prev, had_prev := continuity_test_env_push("cross_skills")
	defer continuity_test_env_pop(dir, prev, had_prev)

	reg: Surface_Registry
	sm: Session_Manager
	eng: Skill_Engine
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	skills_init(&eng, fmt.tprintf("%s/skills", dir))
	defer {
		skills_destroy(&eng)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}

	// Mock iPhone displaying an invoice receipt
	phone_nodes := [3]Ui_Node{
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.14, 0.70, 0.05}, label = "Invoice #INV-908", native_id = 1},
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.24, 0.70, 0.05}, label = "Vendor: Desert Lens Studio", native_id = 2},
		{role = .Static_Text, flags = {.Enabled, .Ocr_Derived}, bounds = {0.10, 0.34, 0.70, 0.05}, label = "Total: 4.8M SAR", native_id = 3},
	}
	registry_add_mock(&reg, "mock:iphone", .Mock_Surface, "iPhone 16 Pro", "iPhone Mirroring", phone_nodes[:])

	// Mock Mac Notes app
	notes_nodes := [3]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.10, 0.12, 0.70, 0.08}, label = "Note Title", native_id = 10},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.10, 0.26, 0.70, 0.40}, label = "Note Body",  native_id = 11},
		{role = .Button,     flags = {.Enabled, .Focusable},            bounds = {0.10, 0.72, 0.22, 0.08}, label = "Done",       native_id = 12},
	}
	registry_add_mock(&reg, "mock:mac_notes", .Mock_Surface, "Expenses", "Notes", notes_nodes[:])

	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &eng}
	defer delete(ctx.last_surface)

	// Save ONE cross-device skill where step 0 reads/extracts on `"phone"`, writes into `@pipe:expenses`,
	// and step 1 + 2 fill `"mac:Notes"` using the extracted `{amount}` + skill param `{tag}`!
	save_req := `{
		"action": "save",
		"app": "continuity",
		"verify": "none",
		"skill": {
			"name": "log_phone_invoice_to_notes",
			"goal": "Read an invoice total from iPhone, archive it to @pipe:expenses, and log it in Mac Notes",
			"params": [{"name": "tag", "type": "string"}],
			"steps": [
				{"op": "read", "surface": "phone", "extract": "invoice", "as": "amount", "into": "@pipe:expenses"},
				{"op": "fill", "surface": "mac:Notes", "role": "input", "name": "Note Title", "text": "Expense [{tag}]"},
				{"op": "fill", "surface": "mac:Notes", "role": "input", "name": "Note Body", "text": "Logged total: {amount}"},
				{"op": "click", "surface": "mac:Notes", "role": "button", "name": "Done"}
			]
		}
	}`
	spay, serr := continuity_test_mcp_call(&ctx, "cua_skills", save_req)
	testing.expectf(t, !serr, "save cross-surface skill failed: %s", spay)

	// Run the multi-surface skill with ZERO LLM calls!
	run_req := `{"action":"run","app":"continuity","skill":"log_phone_invoice_to_notes","args":{"tag":"Q4"}}`
	rpay, rerr := continuity_test_mcp_call(&ctx, "cua_skills", run_req)
	testing.expectf(t, !rerr && strings.contains(rpay, `"ok":true`), "run cross-surface skill failed: %s", rpay)

	// Verify Mac Notes received the exact extracted iPhone invoice total AND Done button was clicked!
	notes_m := registry_find_mock(&reg, "mock:mac_notes")
	testing.expect_value(t, notes_m.nodes[0].value, "Expense [Q4]")
	testing.expect_value(t, notes_m.nodes[1].value, "Logged total: 4.8M SAR")
	testing.expect_value(t, notes_m.nodes[2].value, "clicked")

	// Verify `@pipe:expenses` also recorded the extracted amount!
	erows, em, eerr := pipe_query("@pipe:expenses", allocator = context.temp_allocator)
	testing.expectf(t, len(eerr) == 0 && em == 1 && erows[0]["amount"] == "4.8M SAR", "unexpected pipe expenses: count=%d err=%q", em, eerr)

	// Also verify a skill using `"op": "handoff"` directly inside `cua_skills`!
	save_ho := `{
		"action": "save",
		"app": "continuity",
		"verify": "none",
		"skill": {
			"name": "handoff_invoice_direct",
			"goal": "Direct 1-step phone invoice handoff to Mac Notes",
			"params": [],
			"steps": [
				{"op": "handoff", "from_surface": "phone", "extract": "invoice", "to_surface": "mac:Notes", "to_role": "input", "to_name": "Note Body"}
			]
		}
	}`
	sh_pay, sh_err := continuity_test_mcp_call(&ctx, "cua_skills", save_ho)
	testing.expectf(t, !sh_err, "save handoff skill failed: %s", sh_pay)

	delete(notes_m.nodes[1].value)
	notes_m.nodes[1].value = strings.clone("")
	rh_pay, rh_err := continuity_test_mcp_call(&ctx, "cua_skills", `{"action":"run","app":"continuity","skill":"handoff_invoice_direct","args":{}}`)
	testing.expectf(t, !rh_err && strings.contains(rh_pay, `"ok":true`), "run handoff skill failed: %s", rh_pay)
	testing.expect_value(t, notes_m.nodes[1].value, "4.8M SAR")
}
