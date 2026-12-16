package cua

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
test_doc_surgery_span_utf8_multilingual_and_emoji :: proc(t: ^testing.T) {
	// Arabic RTL + Spanish accents + 4-byte emoji surrogate pairs
	doc := "🚀 ¡Hola España! مرحبا بالعالم — Q4 target: $1.2M 🎉 and Q4 target: $1.2M"

	// 1st occurrence (0-based): "مرحبا"
	sp_ar := doc_surgery_find_span(doc, "مرحبا", 0)
	testing.expect(t, sp_ar.found, "Arabic substring should be found")
	testing.expect_value(t, doc[sp_ar.byte_start:sp_ar.byte_end], "مرحبا")
	// Prefix "🚀 ¡Hola España! " has 1 astral emoji (2 UTF-16 units) + 15 BMP runes (15 UTF-16 units) = 17 UTF-16 units, 16 runes.
	testing.expect_value(t, sp_ar.rune_start, 16)
	testing.expect_value(t, sp_ar.utf16_start, 17)
	testing.expect_value(t, sp_ar.rune_len, 5)
	testing.expect_value(t, sp_ar.utf16_len, 5)

	// Spanish accented substring
	sp_es := doc_surgery_find_span(doc, "España", 0)
	testing.expect(t, sp_es.found, "Spanish accented substring should be found")
	testing.expect_value(t, doc[sp_es.byte_start:sp_es.byte_end], "España")
	// Prefix "🚀 ¡Hola " has 1 astral emoji (2 UTF-16) + 7 BMP = 9 UTF-16, 8 runes.
	testing.expect_value(t, sp_es.rune_start, 8)
	testing.expect_value(t, sp_es.utf16_start, 9)

	// 2nd occurrence (occurrence = 1) of "Q4 target: $1.2M" after the 🎉 emoji
	sp_occ1 := doc_surgery_find_span(doc, "Q4 target: $1.2M", 1)
	testing.expect(t, sp_occ1.found, "2nd occurrence should be found")
	patched := doc_surgery_apply_span_string(doc, sp_occ1, "Q4 target: $1.8M", context.temp_allocator)
	testing.expect(t, strings.contains(patched, "Q4 target: $1.2M 🎉 and Q4 target: $1.8M"),
		"only 2nd occurrence must be replaced, preserving 1st occurrence and surrounding emoji/RTL text")
	testing.expect(t, strings.has_prefix(patched, "🚀 ¡Hola España! مرحبا بالعالم"),
		"leading emoji/Spanish/Arabic text must remain untouched byte-for-byte")

	// Verify replacement check
	vok, verr := doc_surgery_verify_replacement(doc, patched, "Q4 target: $1.2M", "Q4 target: $1.8M", 1)
	testing.expect(t, vok, verr)

	// Out-of-range occurrence returns not found
	sp_miss := doc_surgery_find_span(doc, "Q4 target: $1.2M", 2)
	testing.expect(t, !sp_miss.found, "occurrence=2 should not match when only 2 exist")

	// Deletion (empty replacement)
	sp_del := doc_surgery_find_span(doc, " 🎉", 0)
	testing.expect(t, sp_del.found)
	deleted := doc_surgery_apply_span_string(doc, sp_del, "", context.temp_allocator)
	testing.expect(t, !strings.contains(deleted, "🎉"), "deleted emoji should be removed")
	dok, derr := doc_surgery_verify_replacement(doc, deleted, " 🎉", "", 0)
	testing.expect(t, dok, derr)
}

@(test)
test_doc_surgery_mcp_patch_text_and_skills_compile :: proc(t: ^testing.T) {
	reg: Surface_Registry
	registry_init(&reg, mock_only = true)
	defer registry_destroy(&reg)

	sm: Session_Manager
	session_manager_init(&sm, enable_overlay = false)
	defer session_manager_destroy(&sm)

	nodes := []Ui_Node{
		{native_id = 10, role = .Text_Field, flags = {.Focusable, .Enabled, .Editable, .Focused}, bounds = {0.05, 0.1, 0.9, 0.8},
		 label = "Document Body",
		 value = "# Q4 Plan\nSummary: café revenue is €100k.\nFootnote: €100k baseline preserved."},
	}
	registry_add_mock(&reg, "mock:doc_1", .Mock_Surface, "Q4 Plan — Pages", "Pages", nodes)

	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// Parse & execute `op: "patch_text"` via `cua_act` with occurrence=0 + critic=true
	args_v, perr := json.parse(transmute([]u8)string(`{
		"surface": "mock:doc_1",
		"actions": [{
			"op": "patch_text",
			"find_text": "€100k",
			"replace_text": "€145k",
			"occurrence": 0,
			"section": "Summary",
			"verify_ocr": true,
			"critic": true
		}]
	}`), allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	payload, is_err := mcp_dispatch_tool(&ctx, "cua_act", args_v.(json.Object), context.temp_allocator)
	testing.expect(t, !is_err, payload)
	testing.expect(t, strings.contains(payload, `"critic_ok":true`), payload)

	// Verify only occurrence 0 changed and the footnote's €100k stayed intact!
	m := registry_find_mock(&reg, "mock:doc_1")
	testing.expect(t, m != nil)
	testing.expect(t, strings.contains(m.nodes[0].value, "café revenue is €145k."), m.nodes[0].value)
	testing.expect(t, strings.contains(m.nodes[0].value, "Footnote: €100k baseline preserved."), m.nodes[0].value)

	// Verify `patch_text` is accepted in `cua_skills` allowlist and compiles into Act_Patch_Text
	testing.expect(t, skills_is_allowed_op("patch_text"), "patch_text must be allowed in cua_skills")
	testing.expect(t, skills_is_allowed_op("jump_to"), "jump_to must be allowed in cua_skills")
}
