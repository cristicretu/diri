package diri

import "core:fmt"
import "core:strings"
import "core:testing"

// The agent cursor diri-cua draws takes the agent's sidebar icon colour (agent_logo_tint),
// passed as DIRI_CUA_TINT=RRGGBB. Monochrome marks (Codex, Pi, ...) pass nothing and the
// cursor uses its own neutral colour.

CUA_TINT_ENV :: "DIRI_CUA_TINT"

// "" for brands drawn in the theme's text colour.
cua_tint_for_logo :: proc(logo_id: Logo_Kind, allocator := context.temp_allocator) -> string {
	th: Theme // zero theme: monochrome brands come back with alpha 0
	c := agent_logo_tint(logo_id, &th)
	if c[3] <= 0 do return ""
	b :: proc(v: f32) -> int { return int(clamp(v, 0, 1) * 255 + 0.5) }
	return fmt.aprintf("%02X%02X%02X", b(c[0]), b(c[1]), b(c[2]), allocator = allocator)
}

cua_tint_for_agent :: proc(agent: Computer_Use_Agent, allocator := context.temp_allocator) -> string {
	#partial switch agent {
	case .Claude: return cua_tint_for_logo(.Claude, allocator)
	case .Agy:    return cua_tint_for_logo(.Gemini, allocator)
	}
	return ""
}

@(test)
test_cua_tint_matches_sidebar_icons :: proc(t: ^testing.T) {
	testing.expect_value(t, cua_tint_for_agent(.Claude), "D97857") // agent_logo_tint(0), Claude coral
	testing.expect_value(t, cua_tint_for_agent(.Agy), "4F8FFA")    // agent_logo_tint(3), Gemini blue
	testing.expect_value(t, cua_tint_for_agent(.Codex), "")        // monochrome mark: cursor's neutral colour
	cfg, ok := computer_use_mcp_config_json("/x/diri-cua", .Claude, "", "", context.temp_allocator)
	testing.expect(t, ok && strings.contains(cfg, `"DIRI_CUA_TINT":"D97857"`), cfg)
	cdx, _ := computer_use_mcp_config_json("/x/diri-cua", .Codex, "", "", context.temp_allocator)
	testing.expect(t, !strings.contains(cdx, "DIRI_CUA_TINT"), cdx)
}
